//! Desktop ownership of Bot snapshots. Views borrow data for one frame only.
const std = @import("std");
const root = @import("desktop.zig");
const view = @import("bot");
const Desktop = root.Desktop;
const Item = root.app.worker.Completion;
const p = root.app.protocol;
const Str = root.Str;
const same = root.wb.same;

pub const Controller = struct {
    view: view.State,
    snapshot: ?std.json.Parsed(p.BotState) = null,
    preview: ?std.json.Parsed(p.BotState) = null,
    timeline: std.ArrayList(p.Entry) = .empty,
    history: std.heap.ArenaAllocator,
    retained: usize = 0,
    has_older: bool = false,
    revision: u64 = 0,
    activate: bool = false,
    tested: ?std.json.Parsed(p.BotRequest) = null,
    test_ok: bool = false,
    failure: [384]u8 = undefined,
    failure_len: usize = 0,
    pending: enum { none, loading, refreshing, streaming, paging, writing } = .none,
    ticket: u64 = 0,
    dirty: bool = false,

    // An ambiguous send failure must not duplicate work when the user retries.
    retry: ?struct { fingerprint: [32]u8, id: [32]u8 } = null,

    pub fn init(a: std.mem.Allocator) !Controller {
        return .{ .view = try view.State.init(a), .history = std.heap.ArenaAllocator.init(a) };
    }
    pub fn deinit(self: *Controller) void {
        self.timeline.deinit(self.history.child_allocator);
        self.history.deinit();
        self.view.deinit();
        if (self.snapshot) |old| old.deinit();
        if (self.preview) |old| old.deinit();
        self.clearTest();
    }
    fn state(self: *const Controller) p.BotState {
        return if (self.snapshot) |snap| snap.value else .{};
    }
    fn applyPreview(self: *Controller, next: std.json.Parsed(p.BotState)) !void {
        var accepted = false;
        defer if (!accepted) next.deinit();
        const current = self.state();
        const list = &self.timeline;
        if (!current.busy or !same(current.bot_id, next.value.bot_id) or list.items.len == 0 or next.value.messages.len != 1) return;
        const msg = next.value.messages[0];
        if (!same(current.active_message, msg.turn_id) or !same(msg.status, "running")) return;
        const tail = list.items[list.items.len - 1];
        if (!same(tail.RunID, msg.turn_id)) return;
        if (self.preview != null and !same(tail.ID, msg.id)) return;
        const rows = try root.wb.bot.entries(next.arena.allocator(), next.value.messages);
        if (rows.len != 1) return;
        if (same(tail.ID, msg.id)) {
            rows[0].Seq = tail.Seq;
            list.items[list.items.len - 1] = rows[0];
        } else {
            rows[0].Seq = tail.Seq + 1;
            try list.append(self.history.child_allocator, rows[0]);
        }
        if (self.preview) |old| old.deinit();
        self.preview = next;
        accepted = true;
        self.revision +%= 1;
    }
    pub fn chatView(self: *const Controller) root.wb.bot.View {
        return .{
            .state = self.state(),
            .timeline = self.timeline.items,
            .revision = self.revision,
            .pending = self.pending == .writing or self.pending == .loading,
            .has_older = self.has_older,
            .loading_older = self.pending == .paging,
        };
    }

    // The live page borrows its snapshot. Copy only rows that outlive that page.
    fn retain(self: *Controller, rows: []p.Entry) !void {
        for (rows) |*row| {
            inline for (.{ "ID", "RunID", "Kind", "Title", "StartedAt", "Text", "Status" }) |key| {
                @field(row, key) = try self.history.allocator().dupe(u8, @field(row, key));
            }
        }
        self.retained += rows.len;
    }

    fn updateRows(self: *Controller, rows: []p.Entry, older: bool, prepend: bool) !void {
        const a = self.history.child_allocator;
        const list = &self.timeline;
        if (prepend) {
            try list.ensureUnusedCapacity(a, rows.len);
            try self.retain(rows);
            const first = list.items[0].Seq - @as(i64, @intCast(rows.len));
            for (rows, 0..) |*row, i| row.Seq = first + @as(i64, @intCast(i));
            list.insertSliceAssumeCapacity(0, rows);
            self.has_older = older;
            return;
        }
        var overlap: usize = 0;
        if (self.retained > 0 and older and rows.len > 0) {
            for (list.items[self.retained..], self.retained..) |entry, i| {
                if (same(entry.ID, rows[0].ID)) {
                    overlap = i;
                    break;
                }
            }
        }
        try list.ensureTotalCapacity(a, overlap + rows.len);
        if (overlap == 0) {
            _ = self.history.reset(.free_all);
            self.retained = 0;
            self.has_older = older;
        } else {
            try self.retain(list.items[self.retained..overlap]);
        }
        list.shrinkRetainingCapacity(overlap);
        // Stable sequence numbers let the regular chat list preserve its scroll anchor.
        const first = if (overlap > 0) list.items[overlap - 1].Seq + 1 else @as(i64, 1 << 40);
        for (rows, 0..) |*row, i| row.Seq = first + @as(i64, @intCast(i));
        list.appendSliceAssumeCapacity(rows);
    }
    fn clearTest(self: *Controller) void {
        // An action may clear this during the same frame that borrowed it.
        self.view.data.test_ref = null;
        self.view.data.test_ok = false;
        self.view.data.test_message = "";
        if (self.tested) |old| old.deinit();
        self.tested = null;
        self.test_ok = false;
    }
    fn failed(self: *Controller, reason: Str) void {
        var n = @min(reason.len, self.failure.len);
        while (n > 0 and !std.unicode.utf8ValidateSlice(reason[0..n])) n -= 1;
        @memcpy(self.failure[0..n], reason[0..n]);
        self.failure_len = n;
    }

    fn clientId(self: *Controller, io: std.Io, method: Str, req: p.BotRequest) !Str {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        for ([_]Str{ method, req.bot_id, req.conversation_id, req.project_id, req.thread_id, req.agent, req.text }) |value| {
            hash.update(std.mem.asBytes(&value.len));
            hash.update(value);
        }
        if (req.routine) |job| {
            const a = self.history.child_allocator;
            const encoded = try std.json.Stringify.valueAlloc(a, job, .{});
            defer a.free(encoded);
            hash.update(encoded);
        }
        const digest = hash.finalResult();
        if (self.retry == null or !std.mem.eql(u8, &self.retry.?.fingerprint, &digest)) {
            var nonce: [16]u8 = undefined;
            try io.randomSecure(&nonce);
            self.retry = .{ .fingerprint = digest, .id = std.fmt.bytesToHex(nonce, .lower) };
        }
        return &self.retry.?.id;
    }
};

pub fn leave(d: *Desktop) void {
    d.work.bot_active = false;
    d.bots.activate = false;
    d.bots.view.open = false;
}

pub fn show(d: *Desktop, panel: root.wb.bot.Panel) !void {
    const b = &d.bots;
    if (b.pending == .writing) return error.BotBusy;
    b.clearTest();
    b.failure_len = 0;
    if (panel == .create) {
        if (d.work.surface.usesSessions()) try d.setSurface(.desktop) else if (d.work.mode != .chat) try d.switchMode(.chat);
        try b.view.edit(null);
    } else {
        const item = b.chatView().current() orelse return error.BotNotFound;
        if (panel == .settings) try b.view.edit(item) else {
            b.view.page = switch (panel) {
                .threads => .threads,
                .tasks => .tasks,
                .dispatch => .dispatch,
                .routines, .create_routine => .routines,
                else => unreachable,
            };
            if (panel == .dispatch) b.view.tasks.newThread();
            if (panel == .create_routine) try b.view.routines.open(null) else if (panel == .routines) b.view.routines.showList();
            b.view.open = true;
        }
    }
    d.c.requestFrame();
    try refresh(d);
}

pub fn paintDialog(d: *Desktop) !void {
    const b = &d.bots;
    const tested = if (b.tested) |t| t.value.bot else null;
    b.view.language = d.modal.language();
    b.view.data = .{
        .state = b.state(),
        .projects = if (d.store.snapshot) |snap| snap.value.Projects orelse &.{} else &.{},
        .active_project = d.store.active_project,
        .runtimes = d.catalog.runtimes,
        .loading = b.pending == .loading,
        .busy = b.pending == .writing or b.pending == .loading,
        .saving = b.pending == .writing and b.activate,
        .error_message = b.failure[0..b.failure_len],
        .test_ref = if (tested) |bot| bot.model else null,
        .test_message = if (b.test_ok) d.work.tr("Model test passed", "模型测试成功") else b.failure[0..b.failure_len],
        .test_ok = b.test_ok,
        .picker_state = &d.modal,
        .images = if (d.work.images) |*cache| cache else null,
        .data_dir = d.config.dir,
    };
    defer b.view.data = .{};
    const c = d.c;
    const old = c.user_data;
    c.user_data = &b.view;
    defer c.user_data = old;
    const bar = if (c.window) |window| window.titlebarInsets() else root.ui.platform.TitlebarInsets{};
    const sheet = root.settings.sheetRect(c.viewport, bar);
    const form = b.view.page == .settings;
    const banner: f32 = if (b.failure_len != 0 and tested == null) 40 else 0;
    const bounds = if (form) root.settings.controls.centered(sheet, 512, 376 + banner) else root.settings.controls.centered(sheet, 800, 620);
    _ = try root.ui.widgets.glassModal(c, c.viewport, bounds, .{
        .id = view.id("bot.dialog"),
        .open = &b.view.open,
        .content = view.body,
        .radius = 14,
        // An inactive window may only present the RPC completion frame.
        .motion = if (!b.view.open and !c.scheduler.window_focused) .none else if (form) .dialog else .sheet,
        .dialog_material = form,
        .scrim_color = if (form) root.settings.dialogScrimColor(c.palette) else root.settings.settingsScrimColor(c.palette),
    });
}

pub fn affectsState(kind: Str) bool {
    return same(kind, "BotChanged") or same(kind, "SettingsUpdated") or same(kind, "RuntimeAuthFinished") or
        std.mem.startsWith(u8, kind, "Project") or std.mem.startsWith(u8, kind, "Thread") or
        same(kind, "RunStarted") or same(kind, "RunFinished") or same(kind, "RunQueued") or same(kind, "RunCancelling");
}

/// Coalesce event batches without losing a change that arrived after a request started.
pub fn refresh(d: *Desktop) !void {
    if (d.worker == null) return;
    const b = &d.bots;
    if (b.pending != .none) {
        b.dirty = true;
        return;
    }
    b.ticket = try d.submit("bot.state", p.BotRequest{
        .bot_id = b.state().bot_id,
        .summary_only = !d.work.bot_active and !b.view.open,
    });
    b.pending = if (b.snapshot == null) .loading else .refreshing;
}

pub fn loadOlder(d: *Desktop) !void {
    const b = &d.bots;
    if (!b.has_older or b.pending != .none or b.timeline.items.len == 0) return;
    const item = b.chatView().current() orelse return;
    b.ticket = try d.submit("bot.state", p.BotRequest{
        .bot_id = item.id,
        .conversation_id = item.conversation_id,
        .before_turn = b.timeline.items[0].ID,
    });
    b.pending = .paging;
}

pub fn progress(d: *Desktop, message_id: Str) !void {
    const b = &d.bots;
    const current = b.state();
    if (!d.work.bot_active or b.pending != .none or !current.busy or !same(message_id, current.active_message)) return;
    b.ticket = try d.submit("bot.state", p.BotRequest{ .bot_id = current.bot_id, .run_id = message_id });
    b.pending = .streaming;
}

fn toggleFavorite(d: *Desktop, model: p.BotModelRef) !void {
    const a = d.prefs.arena.allocator();
    var list: std.ArrayList(p.BotModelRef) = .empty;
    try list.appendSlice(a, d.prefs.value.FavoriteBotModels orelse &.{});
    for (list.items, 0..) |m, i| {
        if (m.eql(model)) {
            _ = list.orderedRemove(i);
            break;
        }
    } else {
        try list.append(a, .{
            .source = try a.dupe(u8, model.source),
            .provider_id = try a.dupe(u8, model.provider_id),
            .model_id = try a.dupe(u8, model.model_id),
        });
    }
    d.prefs.value.FavoriteBotModels = if (list.items.len > 0) list.items else null;
    d.changed();
}

pub fn sink(ptr: ?*anyopaque, action: view.Action) void {
    const d: *Desktop = @ptrCast(@alignCast(ptr.?));
    handle(d, action) catch |err| d.noticeError(err);
    d.c.requestFrame();
}

pub fn send(d: *Desktop, id: Str, conversation: Str, text: Str) !void {
    const item = d.bots.chatView().current() orelse return error.BotNotFound;
    if (!d.work.bot_active or !same(item.id, id) or !same(item.conversation_id, conversation)) return error.BotChanged;
    if (text.len > view.max_message_bytes) return error.MessageTooLong;
    try handle(d, .{ .send = text });
}

fn readAvatar(a: std.mem.Allocator, io: std.Io, path: Str) ![]u8 {
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    if (stat.kind != .file or stat.size > 12 << 20) return error.InvalidAvatar;
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(12 << 20));
}

fn avatarKey(bytes: Str) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn chooseAvatar(d: *Desktop) !void {
    const path = try root.ui.platform.selectPath(d.a, d.window, .file) orelse return;
    defer d.a.free(path);
    const bytes = try readAvatar(d.a, d.io, path);
    defer d.a.free(bytes);
    var img = try @import("rich").image_decode.decode(d.a, bytes);
    defer img.deinit(d.a);
    const form = &d.bots.view.form;
    const a = form.pool.allocator();
    const key = try a.dupe(u8, &avatarKey(bytes));
    form.photo_path = try a.dupe(u8, path);
    form.draft.avatar = key;
}

fn saveAvatar(a: std.mem.Allocator, io: std.Io, dir: Str, path: Str, key: Str) !void {
    const bytes = try readAvatar(a, io, path);
    defer a.free(bytes);
    // The source can be replaced between the picker and Save.
    if (!same(key, &avatarKey(bytes))) return error.AvatarChanged;
    const dst = try std.fs.path.join(a, &.{ dir, "bot-avatars", key });
    defer a.free(dst);
    var tmp = try std.Io.Dir.cwd().createFileAtomic(io, dst, .{
        .make_path = true,
        .replace = true,
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer tmp.deinit(io);
    try tmp.file.writeStreamingAll(io, bytes);
    try tmp.replace(io);
}

pub fn handle(d: *Desktop, action: view.Action) !void {
    const b = &d.bots;
    var req = p.BotRequest{ .bot_id = b.state().bot_id };
    const method: Str = switch (action) {
        .manage_providers => return d.settingsTab(.model_providers),
        .choose_avatar => return chooseAvatar(d) catch d.notice(d.work.tr("Choose a valid image up to 12 MB.", "请选择不超过 12 MB 的有效图片。")),
        .toggle_favorite => |ref| return toggleFavorite(d, ref),
        .open_thread => |target| {
            if (d.work.surface.usesSessions()) try d.setSurface(.desktop) else try d.switchMode(.chat);
            return d.select(target.project_id, target.thread_id);
        },
        .refresh => {
            b.failure_len = 0;
            return refresh(d);
        },
        .select => |id| blk: {
            if (d.work.surface.usesSessions()) try d.setSurface(.desktop) else if (d.work.mode != .chat) try d.switchMode(.chat);
            req.bot_id = id;
            break :blk "bot.state";
        },
        .save => |bot| blk: {
            req.bot_id = bot.id;
            req.bot = bot;
            break :blk "bot.save";
        },
        .delete => |id| blk: {
            req.bot_id = id;
            break :blk "bot.delete";
        },
        .test_model => |bot| blk: {
            req.bot_id = bot.id;
            req.bot = bot;
            break :blk "bot.models.test";
        },
        .send => |text| blk: {
            req.text = text;
            break :blk "bot.send";
        },
        .routine => |v| blk: {
            const current = b.chatView().current() orelse return error.BotNotFound;
            req.conversation_id = current.conversation_id;
            req.routine_action = v.action;
            req.routine = v.value;
            if (v.action == .save and v.value.id.len == 0) req.client_id = try b.clientId(d.io, "bot.routine", req);
            break :blk "bot.routine";
        },
        .dispatch => |v| blk: {
            req.project_id = v.project_id;
            req.thread_id = v.thread_id;
            req.agent = v.agent;
            req.text = v.task;
            break :blk "bot.dispatch";
        },
        .cancel => |id| blk: {
            req.run_id = id;
            break :blk "bot.cancel";
        },
        .stop => blk: {
            req.run_id = b.state().active_message;
            break :blk "bot.stop";
        },
        .decide => |v| blk: {
            req.approval_id = v.id;
            req.decision = v.decision;
            break :blk "bot.decide";
        },
    };
    if (b.pending == .writing or (b.pending == .loading and action != .select)) return error.BotBusy;
    if (action == .save and b.view.form.photo_path.len > 0) {
        saveAvatar(d.a, d.io, d.config.dir, b.view.form.photo_path, action.save.avatar) catch {
            d.notice(d.work.tr("Couldn't save the avatar. Select the image again.", "头像保存失败，请重新选择图片。"));
            return;
        };
    }
    if (action == .send or action == .dispatch) {
        const item = b.chatView().current() orelse return error.BotNotFound;
        req.conversation_id = item.conversation_id;
        req.client_id = try b.clientId(d.io, method, req);
    }
    b.ticket = try d.submit(method, req);
    b.activate = action == .select or action == .save;
    b.pending = if (action == .select) .loading else .writing;
    b.failure_len = 0;
    b.clearTest();
}

fn failureText(d: *Desktop, code: Str, fallback: Str) Str {
    const s = &d.work;
    if (same(code, "InvalidBotTime")) return s.tr("Enter a valid future time. Repeating intervals must be at least 10 seconds.", "请填写有效的未来时间。重复间隔最短为 10 秒。");
    if (same(code, "BotRoutineBusy")) return s.tr("This routine is queued or already running.", "该任务已在排队或运行中。");
    if (same(code, "BotRoutineChanged")) return s.tr("This routine changed. Reopen it to continue.", "任务已变更，请返回列表重新打开。");
    if (same(code, "BotRoutineLimit")) return s.tr("This Bot already has 64 routines.", "此 Bot 的例行任务已达 64 个上限。");
    if (same(code, "BotModelChanged")) return s.tr("Model connection changed. Check and save the model in Bot settings.", "模型连接已变更，请在 Bot 设置中核对模型并重新保存。");
    if (same(code, "BotProjectRemoved")) return s.tr("Choose a new project in Bot settings.", "原项目已不可用，请在 Bot 设置中重新选择项目。");
    if (same(code, "ModelUnavailable") or same(code, "BotModelRequired")) return s.tr("Select an available model in Bot settings.", "请在 Bot 设置中选择可用的模型。");
    if (same(code, "BotBusy")) return s.tr("Wait for the current task to finish or stop it first.", "请等待当前任务完成，或先停止任务。");
    if (same(code, "BotQueueFull")) return s.tr("The queue is full. Try again after the current turn.", "队列已满，请等当前对话完成后再发送。");
    if (same(code, "ApprovalExpired")) return s.tr("This request is no longer active.", "这次确认请求已失效。");
    if (same(code, "BotUnauthorized")) return s.tr("Check the provider credentials.", "请检查模型供应商的授权。");
    if (same(code, "CommandConflict") or same(code, "BotChanged")) return s.tr("This Bot changed. Check its settings before retrying.", "Bot 配置已更新，请核对设置后重试。");
    return fallback;
}

pub fn complete(d: *Desktop, node: *const Item) !void {
    const b = &d.bots;
    if (node.ticket != b.ticket or b.pending == .none) return;
    const streaming = b.pending == .streaming;
    const was_refresh = b.pending == .refreshing or streaming;
    const paging = b.pending == .paging;
    b.pending = .none;
    defer b.activate = false;
    defer {
        d.c.requestFrame();
        if (b.dirty) {
            b.dirty = false;
            refresh(d) catch |err| d.noticeError(err);
        }
    }
    const test_model = same(node.method, "bot.models.test");
    if (test_model) b.tested = try p.parse(p.BotRequest, d.a, node.params_json);
    const result = node.outcome.rpc catch |err| {
        b.failed(@errorName(err));
        if (!b.view.open and !was_refresh) d.noticeError(err);
        return;
    };
    if (result.response.value.@"error") |err| {
        var buf: [384]u8 = undefined;
        b.failed(failureText(d, err.message, err.noticeText(&buf)));
        if (same(node.method, "bot.decide") or same(err.message, "BotChanged") or same(err.message, "BotRoutineChanged")) b.dirty = true;
        if (!b.view.open) d.notice(b.failure[0..b.failure_len]);
        return;
    }
    const next = result.decode(p.BotState, d.a) catch |err| {
        b.failed(@errorName(err));
        return;
    };
    if (streaming) return b.applyPreview(next);
    if (test_model) {
        defer next.deinit();
        b.test_ok = same(next.value.test_result, "ok");
        if (!b.test_ok) b.failed(next.value.test_result);
        return;
    }
    if (paging) {
        defer next.deinit();
        if (!d.work.bot_active or !same(next.value.bot_id, b.state().bot_id)) return;
        const page = try root.wb.bot.entries(next.arena.allocator(), next.value.messages);
        try b.updateRows(page, next.value.has_older, true);
        b.revision +%= 1;
        return;
    }
    errdefer next.deinit();
    const timeline = try root.wb.bot.entries(next.arena.allocator(), next.value.messages);
    const old = b.state();
    if (same(node.method, "bot.send")) {
        const sent = try p.parse(p.BotRequest, d.a, node.params_json);
        defer sent.deinit();
        try d.work.compose.acceptBotDraft(sent.value.conversation_id, sent.value.text);
        b.retry = null;
    } else if (same(node.method, "bot.routine")) {
        const sent = try p.parse(p.BotRequest, d.a, node.params_json);
        defer sent.deinit();
        b.retry = null;
        b.view.routines.showList();
        if (sent.value.routine_action == .run) b.view.open = false;
        d.work.bot_library = false;
    } else if (same(node.method, "bot.dispatch")) {
        b.retry = null;
        b.view.tasks.succeeded();
        b.view.open = false;
        d.work.bot_library = false;
    }
    if (same(node.method, "bot.save") or same(node.method, "bot.delete")) b.view.open = false;
    const changed = !same(old.bot_id, next.value.bot_id);
    if (b.view.open and b.view.page == .routines) {
        const previous = b.chatView().current();
        const current = (root.wb.bot.View{ .state = next.value }).current();
        if (changed or previous == null or current == null or !same(previous.?.conversation_id, current.?.conversation_id)) b.view.open = false;
    }
    if (changed) {
        d.work.bot_library = false;
        d.work.bot_list.scrollTo(0);
    }
    if (changed or same(node.method, "bot.save")) b.view.tasks.reset();
    if (b.activate) {
        d.work.bot_active = next.value.bot_id.len != 0;
        d.work.side.companions_closed = false;
        d.c.clearSelection();
    } else if (changed and d.work.bot_active) leave(d);
    if (!was_refresh or !same(old.bot_id, next.value.bot_id)) b.failure_len = 0;
    if (!same(old.bot_id, next.value.bot_id)) b.clearTest();
    try b.updateRows(timeline, next.value.has_older, false);
    if (b.preview) |old_preview| old_preview.deinit();
    b.preview = null;
    if (b.snapshot) |prev| prev.deinit();
    b.snapshot = next;
    b.revision +%= 1;
}

test "Bot avatar import checks the selected content and keeps a private copy" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const path = try std.fs.path.join(a, &.{ dir, "avatar.png" });
    const key = avatarKey("original");
    try t.expect(p.Bot.isPhoto(&key));
    var invalid = key;
    invalid[0] = '/';
    try t.expect(!p.Bot.isPhoto(&invalid));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "avatar.png", .data = "changed" });
    try t.expectError(error.AvatarChanged, saveAvatar(t.allocator, t.io, dir, path, &key));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "avatar.png", .data = "original" });
    try saveAvatar(t.allocator, t.io, dir, path, &key);
    try tmp.dir.deleteFile(t.io, "avatar.png");
    const saved = try std.fs.path.join(a, &.{ dir, "bot-avatars", &key });
    try t.expectEqualStrings("original", try readAvatar(a, t.io, saved));
}

test "New Bot preview and saved sidebar icon share the same color" {
    const t = std.testing;
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    const items = [_]p.Bot{ .{ .id = "first" }, .{ .id = "second" } };
    const preview = root.wb.bot.color(d.c, .{ .state = .{ .bots = items[0..1] } }, "");
    const saved = root.wb.bot.color(d.c, .{ .state = .{ .bots = &items } }, "second");
    try t.expectEqualDeep(preview, saved);
}

test "Bot save keeps failed drafts and fully dismisses on the first inactive success frame" {
    const t = std.testing;
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    _ = try d.frame(1000, 710, 1, 0, false);
    try d.bots.view.edit(null);
    try d.bots.view.form.name.setText("Review");
    _ = try d.frame(1000, 710, 1, 0.3, false);
    d.bots.pending = .writing;
    d.bots.ticket = 7;
    var reply = Item{ .allocator = t.allocator, .method = "bot.save", .ticket = 7, .outcome = .{ .rpc = error.BrokenPipe } };
    try complete(&d, &reply);
    _ = try d.frame(1000, 710, 1, 0.6, false);
    try t.expect(d.bots.view.open and d.bots.failure_len > 0);
    try t.expectEqualStrings("Review", d.bots.view.form.name.text());
    try d.event(.{ .focus_change = false });
    d.bots.pending = .writing;
    d.bots.activate = true;
    const saved = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"s","result":{"bot_id":"new","bots":[{"id":"new","name":"Review","avatar":"rocket"}]}}
    , "s");
    defer saved.deinit();
    reply.outcome = .{ .rpc = saved };
    try complete(&d, &reply);
    // Simulate an idle wake with no elapsed animation time or subsequent input.
    _ = try d.frame(1000, 710, 1, 0.6, false);
    try t.expect(!d.bots.view.open and d.work.bot_active and d.c.layout.focus_trap == null);
    try t.expect(!d.c.active[1]);
    try t.expectEqualStrings("rocket", d.bots.chatView().current().?.avatar);
}

test "Bot selection uses the main composer and timeline while isolating drafts and project selection" {
    const t = std.testing;
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    d.prefs.value.ReduceMotion = true;
    _ = try d.frame(1280, 900, 1, 0, false);
    try d.work.compose.draft().editor.setText("thread draft");
    d.work.bot_active = true;
    d.bots.snapshot = try p.parse(p.BotState, t.allocator,
        \\{"bot_id":"selected","bots":[{"id":"selected","name":"Operator"}],"messages":[{"role":"assistant","content":"Hello"}]}
    );
    try d.bots.updateRows(try root.wb.bot.entries(d.bots.snapshot.?.arena.allocator(), d.bots.state().messages), false, false);
    _ = try d.frame(740, 560, 1, 1, false);
    try t.expect(d.work.mode == .chat and d.work.bot_active);
    try t.expect(!d.work.bot_details_visible);
    try t.expect(d.work.stage_rect.w >= 652);
    try t.expectEqualStrings("", d.work.compose.draft().editor.text());
    try d.work.compose.draft().editor.setText("bot draft");
    try t.expectEqualStrings("Hello", d.bots.timeline.items[0].Text);
    try t.expect(d.work.compose.dock_rect.h >= 115);
    try t.expect(d.bots.view.data.state.bots.len == 0);
    try d.bots.view.edit(null);
    _ = try d.frame(1280, 900, 1, 2, false);
    try t.expect(d.bots.view.page == .settings);
    try d.switchMode(.chat);
    _ = try d.frame(1280, 900, 1, 3, false);
    try t.expect(!d.work.bot_active and !d.bots.view.open);
    try t.expectEqualStrings("thread draft", d.work.compose.draft().editor.text());
    try t.expectEqualStrings("", d.store.active_thread);
}

test "Bot history stays anchored as pages arrive and the live page advances" {
    const t = std.testing;
    var b = try Controller.init(t.allocator);
    defer b.deinit();
    var latest = [_]p.Entry{ .{ .ID = "b", .Text = "second" }, .{ .ID = "c" } };
    try b.updateRows(&latest, true, false);
    const anchor = b.timeline.items[0].Seq;
    var earlier = [_]p.Entry{.{ .ID = "a", .Text = "first" }};
    try b.updateRows(&earlier, false, true);
    try t.expectEqual(anchor - 1, b.timeline.items[0].Seq);
    var advanced = [_]p.Entry{ .{ .ID = "c" }, .{ .ID = "d" } };
    try b.updateRows(&advanced, true, false);
    try t.expect(!b.has_older);
    try t.expectEqual(4, b.timeline.items.len);
    try t.expectEqualStrings("second", b.timeline.items[1].Text);
    try t.expectEqual(anchor, b.timeline.items[1].Seq);
    var other = [_]p.Entry{.{ .ID = "other" }};
    try b.updateRows(&other, true, false);
    try t.expectEqual(1, b.timeline.items.len);
    try t.expectEqual(0, b.retained);
    try t.expect(b.has_older);
}

test "Bot keeps turns non-streaming until the completed reply arrives" {
    const t = std.testing;
    var b = try Controller.init(t.allocator);
    defer b.deinit();
    b.snapshot = try p.parse(p.BotState, t.allocator,
        \\{"bot_id":"pilot","busy":true,"active_message":"a","messages":[{"id":"a","turn_id":"a","role":"user","content":"hello"},{"id":"a/live","turn_id":"a","role":"assistant","status":"running","content":"partial"}]}
    );
    try b.updateRows(try root.wb.bot.entries(b.snapshot.?.arena.allocator(), b.state().messages), false, false);
    try t.expectEqual(1, b.timeline.items.len);
    try t.expectEqualStrings("hello", b.timeline.items[0].Text);
    // Streaming preview frames are ignored by entries() even if received from an older daemon.
    const frames = [_]Str{
        \\{"bot_id":"pilot","messages":[{"id":"a/live","turn_id":"a","role":"assistant","status":"running","content":"o"}]}
        ,
        \\{"bot_id":"pilot","messages":[{"id":"a/live","turn_id":"a","role":"assistant","status":"running","content":"ok"}]}
    };
    for (frames) |frame| try b.applyPreview(try p.parse(p.BotState, t.allocator, frame));
    try t.expectEqual(1, b.timeline.items.len);
    try t.expectEqual(0, b.revision);
}

test "Bot details respect the conversation width and project pane settings across themes" {
    const t = std.testing;
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    d.prefs.value.ReduceMotion = true;
    d.work.bot_active = true;
    d.bots.snapshot = try p.parse(p.BotState, t.allocator,
        \\{"bot_id":"x","busy":true,"active_message":"1","bots":[{"id":"x","name":"构建助手"}],"messages":[{"role":"user","id":"1","turn_id":"1","content":"hi"},{"role":"assistant","id":"2","turn_id":"1","content":"**Build** ready"}]}
    );
    try d.bots.updateRows(try root.wb.bot.entries(d.bots.snapshot.?.arena.allocator(), d.bots.state().messages), false, false);
    const original = d.work.workspace_open;
    var now: f64 = 1;
    for (std.enums.values(root.ui.theme.Preset)) |preset| {
        for ([_]bool{ false, true }) |dark| {
            d.prefs.value.Theme = preset.id();
            d.prefs.value.Appearance = if (dark) "dark" else "light";
            _ = try d.frame(1500, 920, 1, now, false);
            now += 1;
            try t.expectEqual(preset, d.c.palette.preset);
            try t.expectEqual(dark, d.c.palette.dark);
            try t.expect(d.work.bot_details_visible and d.work.stage_rect.w >= 652);
            const palette = root.wb.bot.View{ .state = .{ .bots = &.{
                .{ .id = "x" }, .{ .id = "y" }, .{ .id = "z" }, .{ .id = "w" }, .{ .id = "a" }, .{ .id = "b" }, .{ .id = "c" },
            } } };
            for (palette.state.bots) |item| {
                const tint = root.wb.bot.color(d.c, palette, item.id);
                try t.expect(root.ui.theme.contrastRatio(tint, root.ui.theme.hex(0xffffff)) >= 4.5);
            }
        }
    }
    _ = try d.frame(740, 560, 1, now, false);
    try t.expect(!d.work.bot_details_visible);
    const narrow_width = d.work.stage_rect.w;
    root.wb.sidebar.show(&d.work);
    _ = try d.frame(740, 560, 1, now + 1, false);
    try t.expect(d.work.side.expand_in_compact);
    try t.expectEqual(narrow_width, d.work.stage_rect.w);
    d.work.side.expand_in_compact = false;
    try d.togglePane();
    _ = try d.frame(740, 560, 1, now + 2, false);
    try t.expect(d.work.bot_details_visible);
    try t.expectEqual(narrow_width, d.work.stage_rect.w);
    try t.expect(d.work.workspace_rect.isEmpty());
    try t.expectEqual(original, d.work.workspace_open);
}

test "Bot ignores superseded selection, owns the current response and retains scope on failure" {
    const t = std.testing;
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bots.pending = .loading;
    d.bots.ticket = 2;
    const result = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"b","result":{"bot_id":"selected","messages":[{"role":"assistant","content":"answer"}]}}
    , "b");
    var reply = Item{ .allocator = t.allocator, .method = "bot.state", .ticket = 1, .outcome = .{ .rpc = result } };
    try complete(&d, &reply);
    try t.expect(d.bots.snapshot == null);
    reply.ticket = 2;
    try complete(&d, &reply);
    result.deinit();
    try t.expectEqualStrings("selected", d.bots.state().bot_id);
    try t.expectEqualStrings("answer", d.bots.state().messages[0].content);
    d.bots.pending = .writing;
    d.bots.ticket = 3;
    reply.ticket = 3;
    reply.method = "bot.send";
    reply.outcome = .{ .rpc = error.BrokenPipe };
    try complete(&d, &reply);
    try t.expectEqualStrings("selected", d.bots.state().bot_id);
    try t.expect(d.bots.pending == .none and d.bots.failure_len > 0);
}

test "Bot retry covers identical input only and favorites keep provider identities distinct" {
    const t = std.testing;
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    const req = p.BotRequest{ .bot_id = "x", .text = "hello" };
    const original = (try d.bots.clientId(t.io, "bot.send", req))[0..32].*;
    try t.expectEqualStrings(&original, try d.bots.clientId(t.io, "bot.send", req));
    try t.expect(!same(&original, try d.bots.clientId(t.io, "bot.dispatch", req)));
    const a = p.BotModelRef{ .provider_id = "a", .model_id = "shared/name" };
    const b = p.BotModelRef{ .provider_id = "b", .model_id = "shared/name" };
    try toggleFavorite(&d, a);
    try toggleFavorite(&d, b);
    try toggleFavorite(&d, a);
    const favorites = d.prefs.value.FavoriteBotModels.?;
    try t.expectEqual(1, favorites.len);
    try t.expect(favorites[0].eql(b));
}

test "Bot outgoing bubble, typing indicator, and incoming reply animate smoothly and settle to 0 FPS" {
    const t = std.testing;
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.bind(null);
    d.store.connected = true;
    d.prefs.value.ReduceMotion = false;
    d.work.bot_active = true;
    d.work.bot_details = false;

    const loadState = struct {
        fn apply(desk: *Desktop, json: []const u8) !void {
            const next = try p.parse(p.BotState, desk.a, json);
            const rows = try root.wb.bot.entries(next.arena.allocator(), next.value.messages);
            try desk.bots.updateRows(rows, next.value.has_older, false);
            if (desk.bots.snapshot) |prev| prev.deinit();
            desk.bots.snapshot = next;
            desk.bots.revision +%= 1;
        }
    }.apply;

    // 1. Seed existing history: must NOT pop-animate historical bubbles.
    try loadState(&d,
        \\{"bot_id":"x","busy":false,"bots":[{"id":"x","name":"小助手"}],"messages":[
        \\ {"role":"user","id":"m1","turn_id":"t1","created_at":"2026-12-18T14:04:00Z","content":"hi"},
        \\ {"role":"assistant","id":"m2","turn_id":"t1","created_at":"2026-12-18T14:04:05Z","content":"Hello!"}
        \\]}
    );
    var now: f64 = 1.0;
    _ = try d.frame(1000, 720, 1, now, false);
    now += 0.5;
    _ = try d.frame(1000, 720, 1, now, false);
    try t.expectEqual(@as(usize, 0), d.work.timeline.arrival_times.count());
    try t.expect(!d.c.needsFrame());

    // 2. New outgoing message + busy typing indicator arrive: must animate (>0 frames).
    try loadState(&d,
        \\{"bot_id":"x","busy":true,"active_message":"m3","bots":[{"id":"x","name":"小助手"}],"messages":[
        \\ {"role":"user","id":"m1","turn_id":"t1","created_at":"2026-12-18T14:04:00Z","content":"hi"},
        \\ {"role":"assistant","id":"m2","turn_id":"t1","created_at":"2026-12-18T14:04:05Z","content":"Hello!"},
        \\ {"role":"user","id":"m3","turn_id":"t2","created_at":"2026-12-18T14:05:00Z","content":"你好"}
        \\]}
    );
    now += 0.1;
    _ = try d.frame(1000, 720, 1, now, false);
    try t.expect(d.work.timeline.arrival_times.count() == 1);
    try t.expect(d.c.needsFrame());
    now += 0.12;
    _ = try d.frame(1000, 720, 1, now, false);
    try t.expect(d.c.needsFrame());

    // 3. Completed Bot reply arrives: springs in from bottom-left, then settles to 0 FPS.
    try loadState(&d,
        \\{"bot_id":"x","busy":false,"bots":[{"id":"x","name":"小助手"}],"messages":[
        \\ {"role":"user","id":"m1","turn_id":"t1","created_at":"2026-12-18T14:04:00Z","content":"hi"},
        \\ {"role":"assistant","id":"m2","turn_id":"t1","created_at":"2026-12-18T14:04:05Z","content":"Hello!"},
        \\ {"role":"user","id":"m3","turn_id":"t2","created_at":"2026-12-18T14:05:00Z","content":"你好"},
        \\ {"role":"assistant","id":"m4","turn_id":"t2","created_at":"2026-12-18T14:05:08Z","content":"你好！我是你的 Kephal 助手。"}
        \\]}
    );
    now += 0.5;
    _ = try d.frame(1000, 720, 1, now, false);
    try t.expect(d.work.timeline.arrival_times.count() >= 1);
    try t.expect(d.c.needsFrame());
    now += 0.14;
    _ = try d.frame(1000, 720, 1, now, false);
    try t.expect(d.work.timeline.arrival_times.count() >= 1);
    try t.expect(d.c.needsFrame());
    // After 320ms entrance + settle frame, animation clears cleanly back to 0 FPS.
    now += 0.30;
    _ = try d.frame(1000, 720, 1, now, false);
    try t.expectEqual(@as(usize, 0), d.work.timeline.arrival_times.count());
    now += 0.10;
    _ = try d.frame(1000, 720, 1, now, false);
    try t.expect(!d.c.needsFrame());
}
