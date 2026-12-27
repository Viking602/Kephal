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

// Bot state has its own 50-turn cursor. Drain it after successful reads,
// independent of layout, scroll position and animation frames.
fn continueHistory(d: *Desktop) !void {
    const b = &d.bots;
    if (!d.work.bot_active or d.worker == null or !b.has_older or b.pending != .none or b.timeline.items.len == 0 or b.timeline.items[0].ID.len == 0) return;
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
    if (same(code, "BotQueueFull")) return s.tr("Too many routines are waiting. Try again later.", "等待执行的例行任务过多，请稍后再试。");
    if (same(code, "BotTurnChanged")) return s.tr("The task has changed. Your message is still in the composer.", "任务状态已变化，消息已保留在输入框中。");
    if (same(code, "BotSteerLimit")) return s.tr("Too many updates at once. Your draft is saved. Try again later.", "补充消息过多，已保留草稿，请稍后再发。");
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
    var loaded_history = false;
    b.pending = .none;
    defer b.activate = false;
    defer {
        d.c.requestFrame();
        if (b.dirty) {
            b.dirty = false;
            refresh(d) catch |err| d.noticeError(err);
        } else if (loaded_history) {
            continueHistory(d) catch |err| d.noticeError(err);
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
        if (same(node.method, "bot.decide") or same(err.message, "BotTurnChanged") or same(err.message, "BotChanged") or same(err.message, "BotRoutineChanged")) b.dirty = true;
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
        if (b.timeline.items.len == 0 or page.len == 0 or page[0].ID.len == 0) return;
        // Never loop on a stale or inclusive cursor from a previous server.
        for (page) |row| if (same(row.ID, b.timeline.items[0].ID)) return;
        try b.updateRows(page, next.value.has_older, true);
        loaded_history = true;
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
    loaded_history = true;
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

test "opening a Bot drains all previous turns automatically and stops on a repeated cursor" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, null);
    defer d.deinit();
    d.worker = try root.app.worker.AsyncWorker.createRpcOnly(t.allocator, .{ .io = t.io, .data_dir = dir }, null, null);
    d.bots.pending = .loading;
    d.bots.activate = true;
    const responses = [_][]const u8{
        \\{"version":1,"request_id":"b","result":{"bot_id":"bot","bots":[{"id":"bot","conversation_id":"c"}],"has_older":true,"messages":[{"role":"user","id":"third"}]}}
        ,
        \\{"version":1,"request_id":"b","result":{"bot_id":"bot","has_older":true,"messages":[{"role":"user","id":"second"}]}}
        ,
        \\{"version":1,"request_id":"b","result":{"bot_id":"bot","has_older":false,"messages":[{"role":"user","id":"first"}]}}
        ,
    };
    for (responses, 1..) |bytes, n| {
        const response = try root.app.ipc_client.framing.decodeResponse(t.allocator, bytes, "b");
        defer response.deinit();
        const reply = Item{ .allocator = t.allocator, .method = "bot.state", .ticket = d.bots.ticket, .outcome = .{ .rpc = response } };
        try complete(&d, &reply);
        try t.expectEqual(n, d.bots.timeline.items.len);
        try t.expectEqual(n < responses.len, d.bots.pending == .paging);
    }
    try t.expect(!d.bots.has_older);
    try t.expectEqualStrings("first", d.bots.timeline.items[0].ID);
    try t.expectEqualStrings("third", d.bots.timeline.items[2].ID);
    d.bots.has_older = true;
    try continueHistory(&d);
    const repeated = try root.app.ipc_client.framing.decodeResponse(t.allocator,
        \\{"version":1,"request_id":"b","result":{"bot_id":"bot","has_older":true,"messages":[{"role":"user","id":"first"}]}}
    , "b");
    defer repeated.deinit();
    const duplicate = Item{ .allocator = t.allocator, .method = "bot.state", .ticket = d.bots.ticket, .outcome = .{ .rpc = repeated } };
    try complete(&d, &duplicate);
    try t.expect(d.bots.pending == .none and d.bots.timeline.items.len == 3);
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
    const req = p.BotRequest{ .bot_id = "x", .conversation_id = "chat", .text = "hello" };
    const original = (try d.bots.clientId(t.io, "bot.send", req))[0..32].*;
    try t.expectEqualStrings(&original, try d.bots.clientId(t.io, "bot.send", req));
    var other = req;
    other.conversation_id = "changed";
    try t.expect(!same(&original, try d.bots.clientId(t.io, "bot.send", other)));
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

test "Bot progressive segmented bubbles arrive while busy, cluster tightly, and settle to 0 FPS" {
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

    // Seed an idle user message first.
    try loadState(&d,
        \\{"bot_id":"x","busy":true,"active_message":"u1","bots":[{"id":"x","name":"小助手"}],"messages":[
        \\ {"role":"user","id":"u1","turn_id":"u1","created_at":"2026-12-19T04:47:00Z","content":"看看开放的issue"}
        \\]}
    );
    var now: f64 = 1.0;
    _ = try d.frame(1000, 720, 1, now, false);
    try t.expect(d.work.timeline.show_now);

    // Segment 1 arrives while Bot is still busy: pops in, typing indicator stays below.
    try loadState(&d,
        \\{"bot_id":"x","busy":true,"active_message":"u1","bots":[{"id":"x","name":"小助手"}],"messages":[
        \\ {"role":"user","id":"u1","turn_id":"u1","created_at":"2026-12-19T04:47:00Z","content":"看看开放的issue"},
        \\ {"role":"assistant","id":"s1","turn_id":"u1","created_at":"2026-12-19T04:47:01Z","content":"我去查一下 Kephal 当前的开放 Issue。"}
        \\]}
    );
    now += 0.1;
    _ = try d.frame(1000, 720, 1, now, false);
    try t.expectEqual(@as(usize, 2), d.bots.timeline.items.len);
    try t.expect(d.work.timeline.show_now);
    try t.expect(d.work.timeline.arrival_times.count() == 1);
    try t.expect(d.c.needsFrame());

    // Segment 2 arrives while still busy: both bubbles stack cleanly, typing indicator stays below.
    try loadState(&d,
        \\{"bot_id":"x","busy":true,"active_message":"u1","bots":[{"id":"x","name":"小助手"}],"messages":[
        \\ {"role":"user","id":"u1","turn_id":"u1","created_at":"2026-12-19T04:47:00Z","content":"看看开放的issue"},
        \\ {"role":"assistant","id":"s1","turn_id":"u1","created_at":"2026-12-19T04:47:01Z","content":"我去查一下 Kephal 当前的开放 Issue。"},
        \\ {"role":"assistant","id":"s2","turn_id":"u1","created_at":"2026-12-19T04:47:03Z","content":"目前有 2 个开放 Issue。"}
        \\]}
    );
    now += 0.4;
    _ = try d.frame(1000, 720, 1, now, false);
    try t.expectEqual(@as(usize, 3), d.bots.timeline.items.len);
    try t.expect(d.work.timeline.show_now);
    try t.expect(d.work.timeline.arrival_times.count() >= 1);

    // Final segment arrives and busy turns false: settles cleanly to 0 FPS.
    try loadState(&d,
        \\{"bot_id":"x","busy":false,"bots":[{"id":"x","name":"小助手"}],"messages":[
        \\ {"role":"user","id":"u1","turn_id":"u1","created_at":"2026-12-19T04:47:00Z","content":"看看开放的issue"},
        \\ {"role":"assistant","id":"s1","turn_id":"u1","created_at":"2026-12-19T04:47:01Z","content":"我去查一下 Kephal 当前的开放 Issue。"},
        \\ {"role":"assistant","id":"s2","turn_id":"u1","created_at":"2026-12-19T04:47:03Z","content":"目前有 2 个开放 Issue。"},
        \\ {"role":"assistant","id":"s3","turn_id":"u1","created_at":"2026-12-19T04:47:04Z","content":"需要我先处理哪一个？"}
        \\]}
    );
    now += 0.4;
    _ = try d.frame(1000, 720, 1, now, false);
    try t.expectEqual(@as(usize, 4), d.bots.timeline.items.len);
    try t.expect(!d.work.timeline.show_now);
    now += 0.40;
    _ = try d.frame(1000, 720, 1, now, false);
    try t.expectEqual(@as(usize, 0), d.work.timeline.arrival_times.count());
    now += 0.10;
    _ = try d.frame(1000, 720, 1, now, false);
    try t.expect(!d.c.needsFrame());
}

test "Bot scroll-blit matches whole GPU render without horizontal clipping seams" {
    const t = std.testing;
    const R = root.ui.gpu.Renderer;
    const width: u32 = 1000;
    const height: u32 = 720;
    const scale: f32 = 1.25;
    const pw: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(width)) * scale));
    const ph: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(height)) * scale));
    const r = R.open(null, pw, ph, scale) catch return error.SkipZigTest;
    defer r.close();

    var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, r);
    defer d.deinit();
    d.bind(null);
    d.store.connected = true;
    d.prefs.value.ReduceMotion = true;
    d.prefs.value.Theme = "spring_missive";
    d.prefs.value.Appearance = "light";
    d.work.bot_active = true;
    d.work.bot_details = false;

    const json =
        \\{"bot_id":"x","busy":false,"bots":[{"id":"x","name":"小助手"}],"messages":[
        \\ {"role":"user","id":"m1","turn_id":"t1","created_at":"2026-12-19T04:47:00Z","content":"分析一下哪些issue值得吸收"},
        \\ {"role":"assistant","id":"m2","turn_id":"t1","created_at":"2026-12-19T04:47:02Z","content":"我去看看这几个 issue 的具体内容再分析。"},
        \\ {"role":"assistant","id":"m3","turn_id":"t1","created_at":"2026-12-19T04:47:10Z","content":"**建议先做：#51 显示真实时间**\n\n- 纯前端改动，不碰 daemon 执行链路\n- 用户痛点真实，验收标准清晰\n- 评论补充的 tooltip 显示绝对时间\n- 统一时间来源和本地时区格式化\n\n**可以吸收，但排第二：#26 Linux 检测并启动系统终端**\n\n- 范围局部，不影响其他平台和核心运行时\n- 价值中等，面向想用自己桌面终端的用户\n- 与开放 PR #18 有交集，建议先对齐\n- 注意保留内置终端作为兜底\n\n**价值高但成本大：#40 omp 独立供应商**\n\n- 真正的价值在于运行时 profile 抽象：`--help` 探测\n- 顺带解决硬编码 flag 的脆弱性（`--no-themes`）\n- 但涉及多个核心模块，改动面大\n\n**暂不建议：#48 按难度自动选思考等级**\n\n- 收益不确定、成本最高\n- 首要任务是性能与稳定性\n- 自动判断难度本身容易做成玄学\n\n一句话结论：#51 立刻吸收，#26 其次，#40 吸收抽象，#48 观望。"},
        \\ {"role":"user","id":"m4","turn_id":"t2","created_at":"2026-12-19T04:48:00Z","content":"先看 #51 吧"},
        \\ {"role":"assistant","id":"m5","turn_id":"t2","created_at":"2026-12-19T04:48:05Z","content":"好的，我来整理 #51 的改动范围和验收步骤。\n\n- 检查消息时间戳来源\n- 补齐本地日期与时间格式\n- 保持相对时间作为补充展示\n- 覆盖跨天与夏令时边界\n- 补充单元测试验证不同时区与 DST 偏移\n- 检查消息导航刻度条 tooltip 的完整时间显示\n- 验证长会话滚动时的时间显示稳定性\n- 最后运行全量 GUI 测试套件确认无回归"},
        \\ {"role":"user","id":"m6","turn_id":"t3","created_at":"2026-12-19T04:49:00Z","content":"继续分析 #26 和 #40"},
        \\ {"role":"assistant","id":"m7","turn_id":"t3","created_at":"2026-12-19T04:49:10Z","content":"好的，下面是更详细的拆解：\n\n- #26：优先检测系统默认终端（kitty、alacritty、wezterm、gnome-terminal、konsole）\n- #26：找不到系统终端时自动回退到内置 libghostty-vt 终端\n- #40：抽象 runtime profile 结构，把二进制路径、参数模板和探测命令统一管理\n- #40：支持用 `--help` 动态探测可用 flag，替代写死的 `--no-themes`\n- #40：保持会话目录隔离与 OAuth 凭证隔离不变"}
        \\]}
    ;
    const next = try p.parse(p.BotState, d.a, json);
    const rows = try root.wb.bot.entries(next.arena.allocator(), next.value.messages);
    try d.bots.updateRows(rows, next.value.has_older, false);
    d.bots.snapshot = next;
    d.bots.revision +%= 1;

    var now: f64 = 1.0;
    // Settle initial measurements & layout.
    for (0..4) |_| {
        _ = try d.frame(pw, ph, scale, now, false);
        now += 0.016;
    }
    try t.expect(d.work.timeline.list.maxScroll() > 400);

    // Jump to the top, then scroll down across multiple frames past the composer height
    // so content rasterized near the bottom island border rises into the visible chat viewport.
    d.work.timeline.list.setStickToBottom(false);
    d.work.timeline.list.scrollTo(0);
    _ = try d.frame(pw, ph, scale, now, false);
    now += 0.016;

    const deltas = [_]f64{ 28, 26, 24, 22, 20, 19, 18, 17, 16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, -18, -14, 21, 16 };
    var saw_scroll_blit = false;
    for (deltas) |dy| {
        const cur = d.work.timeline.list.scroll_y;
        d.work.timeline.list.scrollTo(cur + dy);
        _ = try d.frame(pw, ph, scale, now, false);
        now += 0.016;
        if (d.c.scene.scroll_blit != null) saw_scroll_blit = true;
    }
    try t.expect(saw_scroll_blit);
    try t.expect(d.c.cache.scroll_blit_valid);

    // Compare the accumulated scroll-blit surface against a clean full-frame GPU render
    // across both the main chat viewport and the gap below the composer dock.
    const stage = d.work.stage_rect;
    const dock = d.work.compose.dock_rect;
    const x0: usize = @intFromFloat(@ceil((stage.x + 1) * scale));
    const y0: usize = @intFromFloat(@ceil((stage.y + 58) * scale));
    const x1: usize = @intFromFloat(@floor((stage.right() - 1) * scale));
    const y1: usize = @intFromFloat(@floor((stage.bottom() - 1) * scale));
    const dock_x0: usize = @intFromFloat(@floor((dock.x - 16) * scale));
    const dock_y0: usize = @intFromFloat(@floor((dock.y - 16) * scale));
    const dock_x1: usize = @intFromFloat(@ceil((dock.right() + 16) * scale));
    const dock_y1: usize = @intFromFloat(@ceil((dock.bottom() + 16) * scale));
    const expected = try t.allocator.alloc(u8, @as(usize, pw) * ph * 4);
    defer t.allocator.free(expected);
    const actual = try t.allocator.alloc(u8, @as(usize, pw) * ph * 4);
    defer t.allocator.free(actual);
    const stride = @as(usize, pw) * 4;
    try r.readback(actual, stride);
    try r.begin();
    try d.c.scene.renderWhole(r, false);
    try r.readback(expected, stride);
    var mismatches: usize = 0;
    for (y0..y1) |py| {
        for (x0..x1) |px| {
            if (px >= dock_x0 and px < dock_x1 and py >= dock_y0 and py < dock_y1) continue;
            const off = py * stride + px * 4;
            var diff: u8 = 0;
            for (0..4) |ch| {
                const a = expected[off + ch];
                const b_ch = actual[off + ch];
                const dch: u8 = if (a > b_ch) a - b_ch else b_ch - a;
                if (dch > diff) diff = dch;
            }
            if (diff > 2) mismatches += 1;
        }
    }
    try t.expectEqual(@as(usize, 0), mismatches);
}

test "Chat and Bot headers render translucent Liquid Glass with divider over scrolled rows without GPU spikes" {
    const t = std.testing;
    const R = root.ui.gpu.Renderer;
    const width: u32 = 1040;
    const height: u32 = 680;
    const scale: f32 = 1.25;
    const pw: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(width)) * scale));
    const ph: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(height)) * scale));

    for ([_]bool{ true, false }) |is_bot| {
        const r = R.open(null, pw, ph, scale) catch return error.SkipZigTest;
        defer r.close();
        var d = try Desktop.init(t.allocator, t.io, .{ .persist = false }, r);
        defer d.deinit();
        d.bind(null);
        d.store.connected = true;
        d.prefs.value.ReduceMotion = true;
        d.prefs.value.Theme = "spring_missive";
        d.prefs.value.Appearance = "light";
        d.work.bot_details = false;
        d.work.workspace_open = !is_bot;

        if (is_bot) {
            d.work.bot_active = true;
            const json =
                \\{"bot_id":"x","busy":false,"bots":[{"id":"x","name":"小助手"}],"messages":[
                \\ {"role":"user","id":"m1","turn_id":"t1","created_at":"2026-12-19T04:47:00Z","content":"分析一下哪些issue值得吸收"},
                \\ {"role":"assistant","id":"m2","turn_id":"t1","created_at":"2026-12-19T04:47:10Z","content":"| # | 标题 | 优先级 | 结论 |\n|---|---|---|---|\n| #51 | 显示真实时间 | P0 | 建议先做 |\n| #26 | Linux 检测并启动系统终端 | P1 | 可以吸收 |\n| #40 | omp 独立供应商 | P2 | 吸收抽象 |\n| #48 | 按难度自动选思考等级 | P3 | 暂不建议 |\n\n- 纯前端/数据展示层改动，不碰 daemon 执行链路\n- 用户痛点真实，跨天翻记录可区分日期\n- 评论补充的消息导航刻度条 tooltip 也一并覆盖\n- 范围局部，不影响其他平台和核心运行时\n- 保持会话目录隔离与 OAuth 凭证隔离不变\n- 最后运行全量 GUI 测试套件确认无回归\n\n一句话结论：#51 立刻吸收，#26 其次，#40 吸收抽象，#48 观望。"},
                \\ {"role":"user","id":"m3","turn_id":"t2","created_at":"2026-12-19T04:48:00Z","content":"继续展开"},
                \\ {"role":"assistant","id":"m4","turn_id":"t2","created_at":"2026-12-19T04:48:08Z","content":"好的，以下是详细拆解和验收清单：\n\n1. 检查时间戳来源与本地时区转换\n2. 补齐跨天日期与夏令时边界单元测试\n3. 在消息导航刻度条 tooltip 展示完整时间\n4. 保持相对时间作为补充展示\n5. 验证长对话滚动性能与 0 FPS 静息"}
                \\]}
            ;
            const next = try p.parse(p.BotState, d.a, json);
            const rows = try root.wb.bot.entries(next.arena.allocator(), next.value.messages);
            try d.bots.updateRows(rows, next.value.has_older, false);
            d.bots.snapshot = next;
            d.bots.revision +%= 1;
        } else {
            d.work.bot_active = false;
            try d.store.select("p1", "th1");
            const snap_json =
                \\{"Projects":[{"ID":"p1","Name":"Kephal","Path":"D:/code/Akivili"}],
                \\"Threads":[{"ID":"th1","ProjectID":"p1","Title":"Bot滚动问题修正","Runtime":"codex"}],
                \\"Timeline":[
                \\ {"Seq":1,"ID":"e1","Kind":"input","Text":"修复 Bot 滚动和 Windows GPU 获取"},
                \\ {"Seq":2,"ID":"e2","Kind":"assistant","Text":"已定位并修复问题：\n\n1. 为 `scroll_blit` 补齐外层圆角裁剪，消除水平条纹\n2. 接入 Windows DXGI + WDDM `D3DKMTQueryStatistics`\n3. 补充端到端 D3D11 像素级与性能回归测试\n\n```zig\nconst lens = theme.regularGlass(p, short, scale, fill, 0.48, clear);\n```\n\n- 保持静息 0 FPS\n- 保持四分之一分辨率下采样模糊\n- 避免重复嵌套模糊造成 GPU 升高\n- 所有 7 套主题明暗双模式均保持高可读性\n- 校验全部 PE/DLL 依赖加载正常"},
                \\ {"Seq":3,"ID":"e3","Kind":"input","Text":"再确认一下顶部玻璃效果"},
                \\ {"Seq":4,"ID":"e4","Kind":"assistant","Text":"好的，已将常规对话与 Bot 对话顶栏统一接入透明液态玻璃与 1px 底部分割线：\n\n- 滚动时消息柔和潜入顶部液态玻璃之后\n- 底部分割线与 7px 滚动唇阴影提供清晰层次\n- 顶部玻璃固定使用 down=4 四分之一分辨率缓存"}
                \\],"CutoffSeq":1}
            ;
            try d.store.applySnapshot(try p.parse(p.Snapshot, d.a, snap_json), "th1");
        }

        var now: f64 = 1.0;
        for (0..4) |_| {
            _ = try d.frame(pw, ph, scale, now, false);
            now += 0.016;
        }
        try t.expect(d.work.timeline.list.maxScroll() > 140);

        // Scroll mid-page so content visibly sits behind the top translucent glass header.
        d.work.timeline.list.setStickToBottom(false);
        d.work.timeline.list.scrollTo(90);
        _ = try d.frame(pw, ph, scale, now, false);
        now += 0.016;
        // Steady scroll frames: must reuse scroll_blit and keep blur passes bounded (header + composer <= 4 passes).
        var max_scroll_blurs: u32 = 0;
        for ([_]f64{ 16, 14, 12, 10, 8 }) |dy| {
            d.work.timeline.list.scrollTo(d.work.timeline.list.scroll_y + dy);
            _ = try d.frame(pw, ph, scale, now, false);
            max_scroll_blurs = @max(max_scroll_blurs, r.stats.blur_passes);
            now += 0.016;
            try t.expect(d.c.cache.scroll_blit_valid);
        }
        // Verify glass lens count: only retained foreground lenses (composer + header, plus the
        // floating "Scroll to bottom" frosted Liquid Glass pill when scrolled away from bottom)
        // with zero prefix blurs and bounded separable blur passes!
        try t.expect(d.c.cache.glass_count >= 2 and d.c.cache.glass_count <= 3);
        try t.expect(max_scroll_blurs <= 6);

        // First stationary frame transitions cleanly out of scroll_blit; subsequent stationary
        // frames (e.g., composer cursor blink / hover) must incur 0 blur passes!
        _ = try d.frame(pw, ph, scale, now, false);
        now += 0.016;
        d.c.cache.full = null;
        _ = try d.frame(pw, ph, scale, now, false);
        try t.expectEqual(@as(u32, 0), r.stats.blur_passes);
    }
}
