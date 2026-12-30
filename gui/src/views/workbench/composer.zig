const std = @import("std");
const b = @import("mod.zig");
const w = b.w;
const rect = b.rect;
const models = @import("model_catalog.zig");
const picker = @import("model_picker.zig");
const marquee = @import("composer_marquee.zig");
const placement = @import("kit_popover");
const Editor = b.core.editor_core.EditorCore;
const A = std.mem.Allocator;

pub const OwnedMention = struct {
    id: []u8,
    raw: []u8,
    agent: []u8,
    model: []u8,
    effort: []u8,

    fn init(a: A, agent: []const u8, model: []const u8, effort: []const u8) !OwnedMention {
        const id = try std.fmt.allocPrint(a, "m-{s}", .{agent});
        errdefer a.free(id);
        const raw = try std.fmt.allocPrint(a, "@{s}", .{agent});
        errdefer a.free(raw);
        const ag = try a.dupe(u8, agent);
        errdefer a.free(ag);
        const mo = try a.dupe(u8, model);
        errdefer a.free(mo);
        const ef = try a.dupe(u8, effort);
        return .{ .id = id, .raw = raw, .agent = ag, .model = mo, .effort = ef };
    }

    fn setModel(self: *OwnedMention, a: A, model: []const u8) !void {
        const next = try a.dupe(u8, model);
        a.free(self.model);
        self.model = next;
    }

    fn setEffort(self: *OwnedMention, a: A, effort: []const u8) !void {
        const next = try a.dupe(u8, effort);
        a.free(self.effort);
        self.effort = next;
    }

    fn toProtocol(self: OwnedMention, a: A) !b.p.AgentMention {
        return .{
            .id = try a.dupe(u8, self.id),
            .raw = try a.dupe(u8, self.raw),
            .agent = try a.dupe(u8, self.agent),
            .model = try a.dupe(u8, self.model),
            .effort = try a.dupe(u8, self.effort),
        };
    }

    fn deinit(self: *OwnedMention, a: A) void {
        a.free(self.id);
        a.free(self.raw);
        a.free(self.agent);
        a.free(self.model);
        a.free(self.effort);
    }
};

pub const OwnedSkill = struct {
    name: []u8,
    path: []u8,

    fn init(a: A, name: []const u8, path: []const u8) !OwnedSkill {
        const nm = try a.dupe(u8, name);
        errdefer a.free(nm);
        const pt = try a.dupe(u8, path);
        return .{ .name = nm, .path = pt };
    }

    fn toProtocol(self: OwnedSkill, a: A) !b.p.SkillInvocation {
        return .{
            .name = try a.dupe(u8, self.name),
            .path = try a.dupe(u8, self.path),
        };
    }

    fn deinit(self: *OwnedSkill, a: A) void {
        a.free(self.name);
        a.free(self.path);
    }
};

const Draft = struct {
    editor: Editor,
    files: std.ArrayList(b.p.Attachment) = .empty,
    exiting_files: std.ArrayList(b.p.Attachment) = .empty,
    delegations: std.ArrayList(OwnedMention) = .empty,
    skills: std.ArrayList(OwnedSkill) = .empty,
    storage: std.heap.ArenaAllocator,
    exiting_storage: std.heap.ArenaAllocator,
    model_storage: std.heap.ArenaAllocator,
    att_from_send: bool = false,
    att_had_items: bool = false,
    effort_bytes: std.ArrayList(u8) = .empty,
    effort_pending: bool = false,
    perm_bytes: std.ArrayList(u8) = .empty,
    tier_bytes: std.ArrayList(u8) = .empty,
    orch_planner_model: std.ArrayList(u8) = .empty,
    orch_planner_effort: std.ArrayList(u8) = .empty,
    orch_executor_model: std.ArrayList(u8) = .empty,
    orch_executor_effort: std.ArrayList(u8) = .empty,
    orch_pending: bool = false,
    dirty_draft: bool = false,
    last_edit_time: f64 = 0,
    hydrated: bool = false,
    model: ?b.Model = null,

    fn init(a: A, initial: []const u8) !Draft {
        var e = try Editor.init(a, .{});
        errdefer e.deinit();
        try e.setText(initial);
        e.moveDocEnd(false);
        return .{
            .editor = e,
            .storage = .init(a),
            .exiting_storage = .init(a),
            .model_storage = .init(a),
        };
    }

    pub fn setModel(d: *Draft, choice: b.Model) !void {
        var next = std.heap.ArenaAllocator.init(d.editor.allocator);
        errdefer next.deinit();
        const chosen = try copyModel(next.allocator(), choice);
        d.model_storage.deinit();
        d.model_storage = next;
        d.model = chosen;
    }

    fn stashExitingAttachments(d: *Draft, items: []const b.p.Attachment, from_send: bool) !void {
        d.exiting_files = .empty;
        _ = d.exiting_storage.reset(.free_all);
        const a = d.exiting_storage.allocator();
        for (items) |file| try d.exiting_files.append(a, try copyFile(a, file));
        d.att_from_send = from_send;
    }

    fn clearExitingAttachments(d: *Draft) void {
        if (d.exiting_files.items.len == 0) return;
        d.exiting_files = .empty;
        _ = d.exiting_storage.reset(.free_all);
        d.att_from_send = false;
    }

    fn clearStructured(d: *Draft) void {
        const a = d.editor.allocator;
        for (d.delegations.items) |*m| m.deinit(a);
        d.delegations.clearRetainingCapacity();
        for (d.skills.items) |*sk| sk.deinit(a);
        d.skills.clearRetainingCapacity();
    }

    fn deinit(d: *Draft) void {
        const a = d.editor.allocator;
        d.clearStructured();
        d.delegations.deinit(a);
        d.skills.deinit(a);
        d.effort_bytes.deinit(a);
        d.perm_bytes.deinit(a);
        d.tier_bytes.deinit(a);
        d.orch_planner_model.deinit(a);
        d.orch_planner_effort.deinit(a);
        d.orch_executor_model.deinit(a);
        d.orch_executor_effort.deinit(a);
        d.editor.deinit();
        d.storage.deinit();
        d.exiting_storage.deinit();
        d.model_storage.deinit();
    }
};

const default_brands = [_][]const u8{ "codex", "claude", "agy", "dim", "pi" };
const default_orch_planners = [_][]const u8{ "gemini-4-neon", "gemini-4-carbon", "gemini-4-argon", "claude-opus-5-5" };
const default_orch_executors = [_][]const u8{ "gemini-4-hydrogen", "claude-sonnet-5-5" };

const PermMode = struct {
    id: []const u8,
    en: []const u8,
    zh: []const u8,
    desc_en: []const u8,
    desc_zh: []const u8,
    icon: w.IconId,
};

const perm_modes = [_]PermMode{
    .{
        .id = "approval-required",
        .en = "Supervised",
        .zh = "需审批",
        .desc_en = "Ask before edits and commands",
        .desc_zh = "修改文件与执行命令前需确认",
        .icon = .lock,
    },
    .{
        .id = "auto-accept-edits",
        .en = "Auto-accept edits",
        .zh = "允许编辑",
        .desc_en = "Approve file edits automatically",
        .desc_zh = "自动允许文件编辑，命令仍需审批",
        .icon = .pen_line,
    },
    .{
        .id = "auto",
        .en = "Auto",
        .zh = "自动审批",
        .desc_en = "Auto-approve safe tool actions",
        .desc_zh = "自动审批常规安全工具操作",
        .icon = .shield_check,
    },
    .{
        .id = "full-access",
        .en = "Full access",
        .zh = "完全访问",
        .desc_en = "Run tools and edits without prompts",
        .desc_zh = "无需逐项确认，直接执行所有操作",
        .icon = .unlock,
    },
};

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
fn setOwnedBytes(a: A, buf: *std.ArrayList(u8), val: []const u8) !void {
    if (std.mem.eql(u8, buf.items, val)) return;
    try buf.ensureTotalCapacity(a, val.len);
    buf.clearRetainingCapacity();
    buf.appendSliceAssumeCapacity(val);
}

pub const DockTransition = struct {
    start: f64,
    duration: f64,
    from_y: f32,
    from_w: f32,
    to_new_session: bool,
    project_only: bool = false,
};

pub const State = struct {
    marquee: marquee.MarqueeState = .{},
    actions: ActionStrip = .{},
    drafts: std.AutoHashMapUnmanaged(u64, Draft) = .empty,
    current: ?u64 = null,
    search: Editor,
    model_list: b.core.virtual_list.VirtualList,
    favorites: std.AutoHashMapUnmanaged(u64, void) = .empty,
    picker_open: bool = false,
    effort_open: bool = false,
    effort_rect: b.R = .{},
    perm_open: bool = false,
    perm_rect: b.R = .{},
    ctx_pop_open: bool = false,
    ctx_rect: b.R = .{},
    tier_open: bool = false,
    tier_rect: b.R = .{},
    orch_open: bool = false,
    orch_rect: b.R = .{},
    worktree_open: bool = false,
    worktree_page: usize = 0,
    worktree_rect: b.R = .{},
    att_visual_h: f32 = 0,
    chip_config_index: ?usize = null,
    chip_config_open: bool = false,
    chip_config_anchor: b.R = .{},
    clipboard_has_files: bool = false,
    clipboard_has_image: bool = false,
    send_on_enter: bool = true,
    trigger_index: usize = 0,
    hidden_trigger: ?u64 = null,
    trigger_key: ?u64 = null,
    picker: picker.State,
    dock_rect: b.R = .{},
    prev_new_session: ?bool = null,
    prev_new_session_project: u64 = 0,
    dock_transition: ?DockTransition = null,
    editor_rect: b.R = .{},
    editor_max_lines: usize = 8,
    model_rect: b.R = .{},
    has_resolved: bool = false,
    resolved_runtime_buf: [32]u8 = undefined,
    resolved_runtime_len: usize = 0,
    resolved_model_buf: [192]u8 = undefined,
    resolved_model_len: usize = 0,
    resolved_provider_buf: [128]u8 = undefined,
    resolved_provider_len: usize = 0,
    resolved_effort_buf: [32]u8 = undefined,
    resolved_effort_len: usize = 0,

    pub fn recordResolved(s: *State, chosen: b.Model, effort: []const u8) void {
        const rt = models.canonical(chosen.runtime);
        const rt_n = @min(rt.len, s.resolved_runtime_buf.len);
        @memcpy(s.resolved_runtime_buf[0..rt_n], rt[0..rt_n]);
        s.resolved_runtime_len = rt_n;

        const m_n = @min(chosen.model.len, s.resolved_model_buf.len);
        @memcpy(s.resolved_model_buf[0..m_n], chosen.model[0..m_n]);
        s.resolved_model_len = m_n;

        const p_n = @min(chosen.provider.len, s.resolved_provider_buf.len);
        @memcpy(s.resolved_provider_buf[0..p_n], chosen.provider[0..p_n]);
        s.resolved_provider_len = p_n;

        const e_n = @min(effort.len, s.resolved_effort_buf.len);
        @memcpy(s.resolved_effort_buf[0..e_n], effort[0..e_n]);
        s.resolved_effort_len = e_n;
        s.has_resolved = rt_n > 0;
    }

    pub fn resolvedRuntime(s: *const State) []const u8 {
        return s.resolved_runtime_buf[0..s.resolved_runtime_len];
    }

    pub fn resolvedModel(s: *const State) []const u8 {
        return s.resolved_model_buf[0..s.resolved_model_len];
    }

    pub fn resolvedProvider(s: *const State) []const u8 {
        return s.resolved_provider_buf[0..s.resolved_provider_len];
    }

    pub fn resolvedEffort(s: *const State) []const u8 {
        return s.resolved_effort_buf[0..s.resolved_effort_len];
    }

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
        f.thread_model = if (f.s.bot_active) .{ .runtime = "bot", .model = f.thread.Model } else threadModel(f);
        const key = if (f.s.machines.host) |host| (if (f.s.machines.new_project.len > 0) b.remote.newDraftKey(host.peer_id, f.s.machines.new_project) else b.remote.draftKey(host.peer_id, f.s.machines.thread_id)) else if (f.s.bot_active) b.keyId(b.id("bot.draft"), f.thread.ID) else b.keyId(b.keyId(b.id("draft"), f.store.active_project), f.store.active_thread);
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
        if (draft_state.perm_bytes.items.len > 0 and f.thread.PermissionMode.len > 0 and
            b.same(draft_state.perm_bytes.items, normalizePermissionMode(f.thread.PermissionMode)))
            draft_state.perm_bytes.clearRetainingCapacity();
        if (s.current == key) return;
        s.current = key;
        s.actions = .{};
        s.picker.row_effort = null;
        if (f.s.machines.host == null and f.thread.Model.len != 0) s.picker.remember(modelKey(selection(f)));
        s.trigger_key = null;
        s.hidden_trigger = null;
        closeAllMenus(s);
        s.ctx_rect = .{};
        f.s.stats_pop_open = false;
        s.att_visual_h = 0;
        s.chip_config_index = null;
    }

    pub fn resetTransition(s: *State) void {
        s.prev_new_session = null;
        s.prev_new_session_project = 0;
        s.dock_transition = null;
    }

    pub fn clearNewSessionOptions(s: *State, project: []const u8) void {
        const key = b.keyId(b.keyId(b.id("draft"), project), "");
        if (s.drafts.getPtr(key)) |d| {
            d.perm_bytes.clearRetainingCapacity();
            d.tier_bytes.clearRetainingCapacity();
            d.orch_pending = false;
            d.orch_planner_model.clearRetainingCapacity();
            d.orch_planner_effort.clearRetainingCapacity();
            d.orch_executor_model.clearRetainingCapacity();
            d.orch_executor_effort.clearRetainingCapacity();
        }
    }

    pub fn draft(s: *State) *Draft {
        return s.drafts.getPtr(s.current.?).?;
    }

    pub fn acceptBotDraft(s: *State, conversation: []const u8, text: []const u8) !void {
        const d = s.drafts.getPtr(b.keyId(b.id("bot.draft"), conversation)) orelse return;
        // A different conversation may be visible, or the user may have kept typing.
        if (b.same(d.editor.text(), text)) try d.editor.setText("");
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
        for (msg.Delegations orelse &.{}) |m| try d.delegations.append(allocator, try OwnedMention.init(allocator, m.agent, m.model, m.effort));
        for (msg.Skills orelse &.{}) |sk| try d.skills.append(allocator, try OwnedSkill.init(allocator, sk.name, sk.path));
        d.hydrated = true;
    }

    /// Called for a native file drop, clipboard file paste, or completed file-picker intent.
    pub fn addAttachment(s: *State, file: b.p.Attachment) !void {
        if (s.current == null) return error.NoActiveComposer;
        const d = s.draft();
        if (d.files.items.len >= 10) return;
        if (file.path.len > 0) {
            for (d.files.items) |existing| {
                if (b.same(existing.path, file.path)) return;
            }
        }
        const a = d.storage.allocator();
        try d.files.append(a, try copyFile(a, file));
    }
};

pub fn closeAllMenus(s: *State) void {
    s.ctx_pop_open = false;
    s.chip_config_open = false;
    s.picker_open = false;
    s.effort_open = false;
    s.perm_open = false;
    s.tier_open = false;
    s.orch_open = false;
    s.worktree_open = false;
}

/// True when the workbench is showing the centered New Session Canvas (no active thread yet).
pub fn isNewSessionCanvas(f: *const b.Frame) bool {
    return !f.store.timeline_pending and f.thread.ID.len == 0 and f.store.timeline.len == 0 and !f.store.has_older and f.run == null;
}

pub fn hasInstallCard(f: *const b.Frame) bool {
    return b.chat.installerHeight(f) > 0;
}

/// Height reserved directly above the composer in centered New Session Canvas mode.
pub fn newSessionHeroTopHeight(f: *const b.Frame) f32 {
    // 44 mark + 12 gap + 36 headline + 10 gap + 28 switch-project pill + 22 bottom gap = 152
    return 152 + b.chat.installerHeight(f);
}

fn threadModel(f: *b.Frame) b.Model {
    const new_session = f.thread.ID.len == 0 and f.thread.Runtime.len == 0;
    const runtime = models.canonical(b.fallback(
        f.thread.Runtime,
        if (new_session)
            b.fallback(f.s.last_runtime, b.fallback(f.project.DefaultRuntime, "codex"))
        else
            b.fallback(f.project.DefaultRuntime, "codex"),
    ));
    var model = b.fallback(
        f.thread.Model,
        if (new_session and f.s.last_runtime.len > 0)
            f.s.last_model
        else
            f.project.DefaultModel,
    );
    if (model.len == 0) {
        if (f.store.settings) |state| if (state.value.settings.runtimes) |configs| if (configs.map.get(runtime)) |config| {
            model = config.model;
        };
    }
    const pref_provider = if (new_session and f.s.last_runtime.len > 0) f.s.last_provider else f.thread.ProviderID;
    var provider: []const u8 = "";
    if (f.store.settings) |state| for (state.value.settings.model_providers orelse &.{}) |p| {
        if (b.same(p.id, pref_provider) or qualifiedBy(model, p.id)) {
            provider = p.id;
            break;
        }
    };
    if (provider.len == 0 or model.len == 0) for (f.s.runtimes) |rt| {
        if (!b.same(models.runtimeID(rt), runtime)) continue;
        const catalog = rt.Models orelse &.{};
        if (model.len == 0 and catalog.len > 0) {
            var default_opt: ?b.p.ModelInfo = null;
            for (catalog) |m| {
                if (!models.modelUsableForRuntime(f, rt, m)) continue;
                if (m.is_default) {
                    default_opt = m;
                    break;
                }
                if (default_opt == null) default_opt = m;
            }
            if (default_opt) |default| {
                model = default.id;
                provider = default.custom_provider_id;
            }
        }
        for (catalog) |m| {
            if (!models.modelUsableForRuntime(f, rt, m)) continue;
            if (m.custom_provider_id.len > 0 and (b.same(m.custom_provider_id, pref_provider) or (b.same(m.id, model) and qualifiedBy(model, m.custom_provider_id)))) {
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

pub fn composerEffort(f: *b.Frame, row: models.Row) []const u8 {
    const d = f.s.compose.draft();
    const configured = if (d.effort_pending) d.effort_bytes.items else blk: {
        if (d.model == null and f.thread.Effort.len != 0) break :blk f.thread.Effort;
        if (d.model == null and f.thread.ID.len == 0 and f.s.last_effort.len != 0) break :blk f.s.last_effort;
        if (f.store.settings) |sets| if (sets.value.settings.runtimes) |rts| if (rts.map.get(row.choice.runtime)) |rt| {
            if (b.same(rt.effort, "persistent") and (f.thread.ID.len > 0 or !row.matches(.{ .runtime = row.choice.runtime, .model = rt.model }))) break :blk "";
            break :blk rt.effort;
        };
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
    if (selected and d.model == null and f.thread.ID.len == 0 and f.s.last_effort.len != 0) return row.effort(f.s.last_effort);
    if (try savedEffort(f, row)) |level| return row.effort(level);
    return row.effort(if (selected and f.thread.Model.len == 0) f.project.DefaultEffort else "");
}

fn normalizePermissionMode(raw: []const u8) []const u8 {
    const mode = std.mem.trim(u8, raw, " \t\r\n");
    for ([_][]const []const u8{
        &.{ "approval-required", "default", "ask", "supervised", "plan" },
        &.{ "auto-accept-edits", "acceptEdits", "accept-edits", "auto_edit" },
        &.{ "auto", "auto-review" },
    }, 0..) |aliases, i| {
        for (aliases) |alias| if (std.ascii.eqlIgnoreCase(mode, alias)) return perm_modes[i].id;
    }
    return "full-access";
}

pub fn activePermissionMode(f: *b.Frame) []const u8 {
    const draft_mode = f.s.compose.draft().perm_bytes.items;
    if (draft_mode.len > 0) return normalizePermissionMode(draft_mode);
    if (std.mem.trim(u8, f.thread.PermissionMode, " \t\r\n").len > 0) return normalizePermissionMode(f.thread.PermissionMode);
    if (f.store.settings) |settings| if (settings.value.settings.runtimes) |configs| {
        if (configs.map.get(selection(f).runtime)) |config| return normalizePermissionMode(config.mode);
    };
    return "full-access";
}

pub fn findPermissionMode(mode: []const u8) PermMode {
    for (perm_modes) |pm| if (b.same(pm.id, mode)) return pm;
    return perm_modes[3];
}

fn permissionDisplay(f: *b.Frame) struct { icon: w.IconId, label: []const u8 } {
    const pm = if (f.s.machines.host) |host| blk: {
        if (!host.control) return .{ .icon = .lock, .label = f.s.tr("Read only", "只读") };
        const remote = std.mem.trim(u8, f.thread.PermissionMode, " \t\r\n");
        if (remote.len == 0) return .{ .icon = .monitor, .label = f.s.tr("Host policy", "主机权限") };
        break :blk findPermissionMode(normalizePermissionMode(remote));
    } else findPermissionMode(activePermissionMode(f));
    return .{ .icon = pm.icon, .label = f.s.tr(pm.en, pm.zh) };
}

fn activeServiceTier(f: *b.Frame, row: ?models.Row) []const u8 {
    const d = f.s.compose.draft();
    if (d.tier_bytes.items.len > 0) return d.tier_bytes.items;
    const def = if (row) |r| r.default_service_tier else "";
    return b.fallback(f.thread.ServiceTier, b.fallback(f.project.DefaultServiceTier, def));
}

fn localizedSpeedTitle(s: *const b.WorkbenchState, tier: []const u8, raw_name: []const u8) []const u8 {
    return switch (classifySpeedTier(tier, raw_name)) {
        .standard => s.tr("Standard", "标准"),
        .fast => s.tr("Fast", "快速"),
        .ultra => s.tr("Ultrafast", "极速"),
    };
}

fn localizedSpeedSubtitle(s: *const b.WorkbenchState, kind: SpeedKind, raw_desc: []const u8) []const u8 {
    return switch (kind) {
        .standard => s.tr("Default speed", "默认速度"),
        .fast => if (b.contains(raw_desc, "2x")) s.tr("2x speed, increased usage", "2 倍速度，消耗更多额度") else s.tr("1.5x speed, higher usage", "1.5 倍速度，用量更多"),
        .ultra => s.tr("Fastest responses for latency-sensitive work", "极速响应，适合对延迟敏感的工作"),
    };
}

// A saved tier can outlive the model that offered it. Both the pill and
// the checkmark must resolve to the same advertised option.
fn speedIndex(tiers: []const b.p.ServiceTierOption, tier: []const u8) usize {
    for (tiers, 0..) |opt, i| if (std.ascii.eqlIgnoreCase(opt.tier, tier)) return i;
    const wanted = classifySpeedTier(tier, "");
    var standard: ?usize = null;
    for (tiers, 0..) |opt, i| {
        const kind = classifySpeedTier(opt.tier, opt.name);
        if (kind == wanted) return i;
        if (kind == .standard and standard == null) standard = i;
    }
    return standard orelse 0;
}

const SpeedKind = enum { standard, fast, ultra };
fn classifySpeedTier(tier: []const u8, label: []const u8) SpeedKind {
    if (b.contains(tier, "ultra") or b.contains(tier, "turbo") or b.contains(tier, "hyper") or b.contains(label, "ultra")) return .ultra;
    if (b.contains(tier, "fast") or b.contains(tier, "priority") or b.contains(label, "fast")) return .fast;
    return .standard;
}

fn supportsSpeedRuntime(rt: []const u8) bool {
    return b.same(rt, "codex") or b.same(rt, "agy") or b.same(rt, "pi") or b.same(rt, "dim");
}

pub fn supportsSteerRuntime(rt: []const u8) bool {
    return b.same(rt, "codex") or b.same(rt, "agy") or b.same(rt, "claude") or b.same(rt, "dim") or b.same(rt, "pi") or b.same(rt, "opencode");
}

pub fn activeRunRuntime(f: *const b.Frame) []const u8 {
    if (f.run) |run| {
        if (run.Runtime.len > 0) return b.p.canonicalRuntimeId(run.Runtime);
    }
    return b.p.canonicalRuntimeId(b.fallback(f.thread_model.runtime, f.thread.Runtime));
}

pub fn canSteer(active: ?b.p.Run, runtime: []const u8) bool {
    const run = active orelse return false;
    return b.same(run.State, "running") and (run.Kind.len == 0 or b.same(run.Kind, "agent")) and supportsSteerRuntime(runtime);
}

test "Steer requires a running steerable agent" {
    const run = b.p.Run{ .Kind = "agent", .State = "running" };
    try std.testing.expect(canSteer(run, "agy"));
    try std.testing.expect(canSteer(run, "claude"));
    try std.testing.expect(!canSteer(run, "unknown"));
    try std.testing.expect(!canSteer(.{ .Kind = "agent", .State = "needs_reconcile" }, "codex"));
    try std.testing.expect(!canSteer(.{ .Kind = "shell", .State = "running" }, "codex"));
}

fn isOrchestratorAvailable(f: *b.Frame, selected: b.Model, current: ?models.Row) bool {
    if (!b.same(selected.runtime, "agy")) return false;
    if (current) |row| if (row.orchestrator != null) return true;
    if (f.thread.Orchestrator != null) return true;
    return b.contains(selected.model, "orchestrator");
}

fn preferredRoleModels(a: A, live: []const []const u8, preferred: []const []const u8) ![]const []const u8 {
    if (live.len == 0) return preferred;
    var matches: std.ArrayList([]const u8) = .empty;
    for (preferred) |want| {
        for (live) |mid| if (std.ascii.eqlIgnoreCase(mid, want)) {
            try matches.append(a, mid);
            break;
        };
    }
    return if (matches.items.len > 0) matches.items else live;
}

fn orchestratorRoles(f: *b.Frame, current: ?models.Row) !b.p.OrchestratorRoleOptions {
    if (current) |row| if (row.orchestrator) |opts| {
        if (opts.planners) |planners| if (planners.len > 0) return opts;
        if (opts.executors) |executors| if (executors.len > 0) return opts;
    };
    const a = f.c.temp();
    var live: std.ArrayList([]const u8) = .empty;
    for (f.s.runtimes) |rt| {
        if (!b.same(models.runtimeID(rt), "agy")) continue;
        for (rt.Models orelse &.{}) |model| {
            if (model.id.len > 0 and !b.contains(model.id, "orchestrator")) try live.append(a, model.id);
        }
        break;
    }
    return .{
        .planners = try preferredRoleModels(a, live.items, &default_orch_planners),
        .executors = try preferredRoleModels(a, live.items, &default_orch_executors),
    };
}

fn activeOrchestrator(f: *b.Frame, opts: b.p.OrchestratorRoleOptions) b.p.OrchestratorConfig {
    const d = f.s.compose.draft();
    const planners = opts.planners orelse &.{};
    const executors = opts.executors orelse &.{};
    const def_p = b.fallback(opts.default_planner, if (planners.len > 0) planners[0] else "");
    const def_e = b.fallback(opts.default_executor, if (executors.len > 0) executors[0] else "");
    const base = if (d.orch_pending) b.p.OrchestratorConfig{
        .planner_model = d.orch_planner_model.items,
        .planner_effort = d.orch_planner_effort.items,
        .executor_model = d.orch_executor_model.items,
        .executor_effort = d.orch_executor_effort.items,
    } else f.thread.Orchestrator orelse b.p.OrchestratorConfig{};
    const runtime: b.p.OrchestratorConfig = blk: {
        if (f.store.settings) |sets| if (sets.value.settings.runtimes) |rts| if (rts.map.get("agy")) |rt| {
            break :blk rt.orchestrator orelse .{};
        };
        break :blk .{};
    };
    return .{
        .planner_model = b.fallback(base.planner_model, b.fallback(runtime.planner_model, def_p)),
        .planner_effort = if (models.isDefault(base.planner_effort)) runtime.planner_effort else base.planner_effort,
        .executor_model = b.fallback(base.executor_model, b.fallback(runtime.executor_model, def_e)),
        .executor_effort = if (models.isDefault(base.executor_effort)) runtime.executor_effort else base.executor_effort,
    };
}

fn shortOrchToken(name: []const u8) []const u8 {
    if (name.len == 0) return "?";
    if (std.mem.lastIndexOfScalar(u8, name, '-')) |idx| {
        const tail = name[idx + 1 ..];
        if (tail.len >= 3 and !std.ascii.isDigit(tail[0])) return tail;
    }
    return name;
}

fn dockSidePadding(width: f32) f32 {
    return if (width < 660) 12 else 15;
}

fn attachmentLayout(dock: b.R, top: f32) b.image_lightbox.AttachmentLayout {
    const side = dockSidePadding(dock.w);
    return .{ .area = rect(dock.x + side, top, @max(1, dock.w - side * 2), 0) };
}

fn attachmentTargetHeight(f: *const b.Frame, files: []const b.p.Attachment, width: f32) f32 {
    if (files.len == 0) return 0;
    var flow = attachmentLayout(rect(0, 0, width, 0), 0);
    for (files) |file| _ = flow.next(f, file);
    return @max(62, flow.heightUsed() + 14);
}

pub const CrossAgentNotice = struct {
    kind: enum { handoff, resume_native },
    from_runtime: []const u8,
    to_runtime: []const u8,
};

fn lastExecutedRuntime(f: *const b.Frame) []const u8 {
    if (f.snap.Timeline) |entries| {
        var i: usize = entries.len;
        while (i > 0) {
            i -= 1;
            const e = entries[i];
            const rt = b.p.canonicalRuntimeId(e.Runtime);
            if (rt.len == 0) continue;
            if (b.same(e.Kind, "assistant") or b.same(e.Kind, "tool") or b.same(e.Kind, "result") or b.same(e.Kind, "input") or b.same(e.Kind, "user")) {
                return rt;
            }
        }
    }
    if (f.snap.Runs) |runs| {
        var i: usize = runs.len;
        while (i > 0) {
            i -= 1;
            const run = runs[i];
            if (f.thread.ID.len > 0 and !b.same(run.ThreadID, f.thread.ID)) continue;
            if (b.same(run.State, "queued")) continue;
            const rt = b.p.canonicalRuntimeId(run.Runtime);
            if (rt.len > 0) return rt;
        }
    }
    return "";
}

fn hasSavedNativeSession(thread: b.p.Thread, runtime: []const u8) bool {
    if (thread.RuntimeSessions) |rs| {
        var it = rs.map.iterator();
        while (it.next()) |kv| {
            if (b.same(b.p.canonicalRuntimeId(kv.key_ptr.*), runtime) and std.mem.trim(u8, kv.value_ptr.*, " \t\r\n").len > 0) {
                return true;
            }
        }
    }
    return b.same(b.p.canonicalRuntimeId(thread.Runtime), runtime) and std.mem.trim(u8, thread.ProviderID, " \t\r\n").len > 0;
}

/// Detect when the user has switched execution Agent on an existing conversation
/// with prior history so the composer can show how context will carry over.
pub fn crossAgentNotice(f: *b.Frame) ?CrossAgentNotice {
    if (f.s.bot_active or f.s.machines.host != null or f.thread.ID.len == 0) return null;
    const entries = f.snap.Timeline orelse return null;
    if (entries.len == 0) return null;
    const from_rt = lastExecutedRuntime(f);
    if (from_rt.len == 0) return null;
    const to_rt = b.p.canonicalRuntimeId(selection(f).runtime);
    if (to_rt.len == 0 or b.same(from_rt, to_rt)) return null;
    return .{
        .kind = if (hasSavedNativeSession(f.thread, to_rt)) .resume_native else .handoff,
        .from_runtime = from_rt,
        .to_runtime = to_rt,
    };
}

fn paintCrossAgentBanner(f: *b.Frame, r: b.R, notice: CrossAgentNotice) !void {
    const c = f.c;
    const p = c.palette;
    const to_name = models.runtimeName(notice.to_runtime);
    const is_resume = notice.kind == .resume_native;
    const tint = if (is_resume) p.success else p.accent;
    const bg = b.ui.theme.withAlpha(tint, if (p.dark) 0.12 else 0.08);
    const rim = b.ui.theme.withAlpha(tint, if (p.dark) 0.28 else 0.22);
    const hit = try c.control(b.id("composer.handoff_notice"), r, false);
    try c.border(r, 8, bg, rim, 1);

    var x = r.x + 8;
    const icon_y = r.y + (r.h - 12) * 0.5;
    try c.runtimeBrand(notice.from_runtime, rect(x, icon_y, 12, 12), null);
    x += 15;
    try c.labelWeight(rect(x, r.y, 12, r.h), "→", 11, .medium, p.text_subtle, true);
    x += 14;
    try c.runtimeBrand(notice.to_runtime, rect(x, icon_y, 12, 12), null);
    x += 18;

    const msg = if (is_resume) (if (f.s.language == .en)
        try std.fmt.allocPrint(c.temp(), "Next message returns to {s} and syncs recent context", .{to_name})
    else
        try std.fmt.allocPrint(c.temp(), "下一条消息将切回 {s} 并同步期间上下文", .{to_name})) else (if (f.s.language == .en)
        try std.fmt.allocPrint(c.temp(), "Next message switches to {s} with context handoff", .{to_name})
    else
        try std.fmt.allocPrint(c.temp(), "下一条消息将切换至 {s} 并自动接续上下文", .{to_name}));
    try c.labelWeight(rect(x, r.y, @max(0, r.right() - x - 8), r.h), msg, 11.5, .medium, p.text_muted, false);

    if (hit.hovered) {
        const tip = if (is_resume) (if (f.s.language == .en)
            try std.fmt.allocPrint(c.temp(), "Resumes {s} and carries only new messages and changes made while away.", .{to_name})
        else
            try std.fmt.allocPrint(c.temp(), "发送后将续接 {s} 原有会话，并自动补充期间新增对话与改动。", .{to_name})) else (if (f.s.language == .en)
            try std.fmt.allocPrint(c.temp(), "Passes a compact work ledger and key history to {s}, with on-demand recall for older details.", .{to_name})
        else
            try std.fmt.allocPrint(c.temp(), "发送后将向 {s} 传递工作记录与关键历史，较早细节可按需检索。", .{to_name}));
        try tooltipDelayed(c, r, tip, 0.25);
    }
}

pub fn bounds(f: *b.Frame, pane: b.R) b.R {
    return restBounds(f, pane);
}

const dock_margin: f32 = 10;

pub fn restBounds(f: *b.Frame, pane: b.R) b.R {
    const s = &f.s.compose;
    const d = s.draft();
    if (f.s.bot_active) {
        const width = b.columnWidth(pane);
        const metrics = w.measureEditor(f.c, &d.editor, .{ .font = .{ .px = f.s.chat_font_size } }, @max(1, width - 104));
        s.editor_max_lines = @intFromFloat(std.math.clamp(@floor((pane.h * 0.42 - 32) / metrics.line_height), 1, 8));
        // Keep the floating dock's 115 DIP footprint. One-line chats use its bottom edge.
        const h = @max(115, @ceil(metrics.height(1, s.editor_max_lines)) + 32);
        return rect(pane.x + (pane.w - width) / 2, pane.bottom() - h - 22, width, h);
    }
    const new_session = isNewSessionCanvas(f);
    // Cover the message column with 6 DIPs to spare per side at the rounded edges.
    const max_w: f32 = if (new_session) 660 else b.max_column_width + 12;
    const width = @min(max_w, @max(1, pane.w - 44));
    const side_pad = dockSidePadding(width);
    const target_file_h = attachmentTargetHeight(f, d.files.items, width);
    const file_h: f32 = if (s.att_visual_h > 0.5)
        s.att_visual_h
    else if (d.files.items.len > 0 and f.c.instant_transition)
        target_file_h
    else
        0;
    const ann_h = b.chat_annotations.stripHeight(&f.s.timeline.annotations);
    const structured_h: f32 = if (d.delegations.items.len > 0 or d.skills.items.len > 0) 28 else 0;
    const handoff_h: f32 = if (crossAgentNotice(f) != null) 28 else 0;
    const margin = std.math.clamp(pane.h * 0.05, 14, 22);
    const extra_h = file_h + ann_h + structured_h + handoff_h;
    const max_h = @max(1, pane.h - margin);
    // Use the same limit for the measured height and the editor's internal
    // scroll. A large font may fill the dock with fewer than eight lines.
    const metrics = w.measureEditor(f.c, &d.editor, .{ .font = .{ .px = f.s.chat_font_size }, .inline_tokens = sessionRefTokens }, @max(1, width - side_pad * 2 - 16));
    const limit = @min(max_h, if (new_session) pane.h * 0.42 else pane.h * 0.55);
    s.editor_max_lines = @intFromFloat(std.math.clamp(@floor((limit - extra_h - 80) / metrics.line_height), 1, 8));
    const height = @min(max_h, @max(118, @ceil(metrics.height(1, s.editor_max_lines)) + 80) + extra_h);

    if (new_session) {
        const hero_top = newSessionHeroTopHeight(f);
        const below_cards: f32 = if (hasInstallCard(f)) dock_margin else 18 + 84;
        const total_stack = hero_top + height + below_cards;
        const stack_y = pane.y + @max(12, (pane.h - total_stack) * 0.44);
        const max_y = @max(pane.y + 12, pane.bottom() - height - margin);
        const dock_y = std.math.clamp(stack_y + hero_top, pane.y + 12, max_y);
        return rect(pane.x + (pane.w - width) / 2, dock_y, width, height);
    }

    return rect(pane.x + (pane.w - width) / 2, pane.bottom() - height - margin, width, height);
}

/// Animate the composer dock smoothly between bottom-docked conversation mode and
/// the centered New Session home page (and gently cross-rise hero text when switching
/// projects while already on the New Session home page).
pub fn animatedBounds(f: *b.Frame, pane: b.R, target: b.R) b.R {
    if (f.s.bot_active) {
        f.s.compose.resetTransition();
        return target;
    }
    const c = f.c;
    const s = &f.s.compose;
    // Ignore transient empty frames while an existing thread's snapshot is still loading.
    const is_new = isNewSessionCanvas(f) and f.store.active_thread.len == 0;
    const proj_key = b.keyId(b.id("compose.proj"), f.project.ID);
    const motion_ok = !c.paused() and !c.instant_transition and !c.scheduler.reduce_motion;

    if (s.prev_new_session == null) {
        s.prev_new_session = is_new;
        s.prev_new_session_project = proj_key;
        s.dock_transition = null;
    } else if (s.prev_new_session.? != is_new) {
        s.prev_new_session = is_new;
        s.prev_new_session_project = proj_key;
        if (motion_ok and !s.dock_rect.isEmpty()) {
            s.dock_transition = .{
                .start = c.now,
                .duration = if (is_new) 0.36 else 0.26,
                .from_y = s.dock_rect.y,
                .from_w = s.dock_rect.w,
                .to_new_session = is_new,
                .project_only = false,
            };
        } else {
            s.dock_transition = null;
        }
    } else if (is_new and s.prev_new_session_project != proj_key) {
        s.prev_new_session_project = proj_key;
        if (motion_ok) {
            s.dock_transition = .{
                .start = c.now,
                .duration = 0.22,
                .from_y = target.y,
                .from_w = target.w,
                .to_new_session = true,
                .project_only = true,
            };
        } else {
            s.dock_transition = null;
        }
    }

    const tr = s.dock_transition orelse return target;
    if (!motion_ok) {
        s.dock_transition = null;
        return target;
    }
    const age = c.now - tr.start;
    if (age >= tr.duration) {
        s.dock_transition = null;
        return target;
    }
    c.animate();
    if (tr.project_only) return target;
    const glide_dur: f64 = if (tr.to_new_session) 0.27 else 0.25;
    const gt = std.math.clamp(age / glide_dur, 0.0, 1.0);
    const u: f32 = @floatCast(b.core.motion.Easing.sample(.workspaceOpen, gt));
    const y = tr.from_y + (target.y - tr.from_y) * u;
    const w_cur = tr.from_w + (target.w - tr.from_w) * u;
    const x = pane.x + (pane.w - w_cur) / 2.0;
    return rect(x, y, w_cur, target.h);
}

fn hasStructuredDraft(d: *const Draft) bool {
    return d.files.items.len > 0 or d.skills.items.len > 0 or d.delegations.items.len > 0;
}

pub const SteerBlock = enum {
    empty,
    structured,
    attachments,

    pub fn hint(self: SteerBlock, s: *const b.WorkbenchState) []const u8 {
        return switch (self) {
            .empty => s.tr("Empty messages cannot be used for steering", "空消息无法插话"),
            .structured => s.tr("This agent can only queue messages with skills or delegations", "当前代理仅支持排队发送带技能或委派的消息"),
            .attachments => s.tr("This agent can only queue messages with attachments", "当前代理仅支持排队发送带附件的消息"),
        };
    }
};

/// Drafts and queued messages must use the same runtime capabilities.
pub fn steerBlock(runtime: []const u8, attachments: bool, structured: bool) ?SteerBlock {
    if (structured and !b.same(runtime, "codex")) return .structured;
    if (attachments and !(b.same(runtime, "codex") or b.same(runtime, "claude") or b.same(runtime, "pi") or b.same(runtime, "agy"))) return .attachments;
    return null;
}

fn draftSteerBlock(d: *const Draft, runtime: []const u8) ?SteerBlock {
    return steerBlock(runtime, d.files.items.len > 0, d.delegations.items.len > 0 or d.skills.items.len > 0);
}

pub fn steerHint(f: *const b.Frame, shortcut: bool) []const u8 {
    if (b.same(activeRunRuntime(f), "opencode")) {
        return if (shortcut)
            f.s.tr("OpenCode reads this before its next model call · Alt+Enter", "OpenCode 会在下次调用模型前读取这条消息 · Alt+Enter")
        else
            f.s.tr("OpenCode reads this before its next model call", "OpenCode 会在下次调用模型前读取这条消息");
    }
    return if (shortcut)
        f.s.tr("Send guidance to the active turn · Alt+Enter", "向当前回合发送引导消息 · Alt+Enter")
    else
        f.s.tr("Send guidance to the active turn", "向当前回合发送引导消息");
}

fn submitBot(f: *b.Frame) !void {
    const editor = &f.s.compose.draft().editor;
    const text = std.mem.trim(u8, editor.text(), " \n\r\t");
    if (editor.composition() != null or text.len == 0 or f.s.bots.pending) return;
    if (!f.s.bots.canSend()) return f.emit(.{ .bot_panel = .settings });
    b.chat.recordLaunch(f, f.s.compose.editor_rect, text);
    return f.emit(.{ .bot_send = .{
        .id = f.s.bots.state.bot_id,
        .conversation = f.thread.ID,
        .text = try f.c.temp().dupe(u8, editor.text()),
    } });
}

test "Bot sends always address the conversation, including while busy" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var store = try b.Store.init(t.allocator, "bot-chat");
    defer store.deinit();
    var state = try b.WorkbenchState.init(t.allocator);
    defer state.deinit();
    state.bot_active = true;
    state.bots.state = .{
        .bot_id = "pilot",
        .busy = true,
        .active_message = "current",
        .bots = &.{.{ .id = "pilot", .conversation_id = "chat", .model = .{ .model_id = "model" } }},
    };
    try c.beginFrame(740, 560, 1, 1);
    var f = b.Frame{ .c = c, .s = &state, .store = &store, .snap = .{}, .thread = .{ .ID = "chat", .Runtime = "bot", .Title = "Pilot" } };
    try state.compose.bind(&f);
    const placeholder = composerPlaceholder(&f);
    f.run = .{ .ID = "current", .ThreadID = "chat", .Runtime = "bot", .State = "running" };
    try t.expectEqualStrings(placeholder, composerPlaceholder(&f));
    try state.compose.draft().editor.setText("只看测试");
    state.compose.send_on_enter = true;
    try t.expect(try intercept(&f, .enter, .{}));
    try t.expect(try intercept(&f, .enter, .{ .alt = true }));
    try t.expect(!try intercept(&f, .enter, .{ .shift = true }));
    f.run = null;
    state.bots.state.busy = false;
    state.bots.state.active_message = "";
    try submitMode(&f, false);
    state.bots.pending = true;
    try submitMode(&f, false);
    try t.expectEqual(3, f.actions.items.len);
    for (f.actions.items) |action| {
        const msg = action.bot_send;
        try t.expectEqualStrings("pilot", msg.id);
        try t.expectEqualStrings("chat", msg.conversation);
        try t.expectEqualStrings("只看测试", msg.text);
    }
    _ = try c.finishFrame(false);
}

test "agenticFS existing conversations retain the selector at minimum size and when disabled" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var local = try b.Store.init(t.allocator, "local");
    defer local.deinit();
    var state = try b.WorkbenchState.init(t.allocator);
    defer state.deinit();
    try c.beginFrame(740, 560, 1, 1);
    var f = b.Frame{ .c = c, .s = &state, .store = &local, .snap = .{}, .thread = .{ .ID = "view" } };
    state.workspace_mode = "isolated";
    try t.expect(!showWorkspaceStrip(&f));
    local.settings = try b.p.parse(b.p.SettingsState, t.allocator,
        \\{"agenticfs":{"enabled":true,"revision":1}}
    );
    f.project.ID = "first";
    try t.expect(showWorkspaceStrip(&f));
    f.project.ID = "second";
    try t.expect(showWorkspaceStrip(&f));
    try t.expectEqualStrings("local", activeWorkspaceMode(&f));
    f.thread.WorkspaceMode = "agenticfs";
    f.thread.WorkspaceToken = "lease";
    f.thread.WorkspaceName = "A";
    f.thread.WorkspaceState = "snapshot";
    f.thread.WorkspaceID = "A";
    f.thread.WorkspaceRevision = 5;
    state.workspace_status = .{ .workspace_token = "lease", .latest_preview = .{
        .source_id = "A",
        .source_validation = "passed",
        .clean = true,
        .candidate_validation = "failed",
        .revision = 5,
    } };
    const subtitle = try previewSubtitle(&f);
    for ([_][]const u8{ state.tr("passed", "通过"), state.tr("clean", "无冲突"), state.tr("failed", "失败") }) |label|
        try t.expect(std.mem.indexOf(u8, subtitle, label) != null);
    state.workspace_status.latest_preview.?.candidate_validation = "passed";
    state.workspace_status.latest_preview.?.validation_blocked = true;
    try t.expectEqualStrings(state.tr("A previous check still blocks this merge", "仍有未通过的验证，暂不能合并"), try previewSubtitle(&f));
    f.thread.WorkspaceRevision += 1;
    try t.expectEqualStrings(state.tr("Workspace changed. Preview again.", "工作区已变化，请重新预览"), try previewSubtitle(&f));
    local.settings.?.value.agenticfs = .{ .enabled = false, .revision = 2 };
    try t.expect(!agenticEnabled(&f));
    try t.expect(showWorkspaceStrip(&f));
    try t.expectEqualStrings("agenticfs", activeWorkspaceMode(&f));
    try state.compose.bind(&f);
    const r = restBounds(&f, rect(0, 0, 652, 480));
    try paint(&f, r);
    const selector = state.compose.worktree_rect;
    try t.expect(selector.w > 40 and selector.y > state.compose.editor_rect.bottom());
    try t.expectEqual(state.compose.perm_rect.y, selector.y);
    try t.expectEqual(Toolbar.height, selector.h);
    try t.expect(selector.bottom() <= r.bottom() - 12);
    try t.expectEqual(@as(f32, 458), r.bottom());
    _ = try c.finishFrame(false);
}

test "workspace controls share the single-row composer lens without shifting the dock, editor or toolbar" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var local = try b.Store.init(t.allocator, "local");
    defer local.deinit();
    local.settings = try b.p.parse(b.p.SettingsState, t.allocator,
        \\{"agenticfs":{"enabled":false,"revision":1}}
    );
    var state = try b.WorkbenchState.init(t.allocator);
    defer state.deinit();
    var f = b.Frame{ .c = c, .s = &state, .store = &local, .snap = .{}, .project = .{ .ID = "p", .Branch = "main" }, .thread = .{ .ID = "view", .Runtime = "codex" } };
    const pane = rect(0, 0, 652, 480);
    state.content_rect = pane;
    c.scheduler.reduce_motion = true;
    c.palette.glass_level = 1;
    var editor: b.R = undefined;
    var toolbar: b.R = undefined;
    var body: b.R = undefined;
    for ([_]bool{ false, true, false }, 0..) |enabled, i| {
        try c.beginFrame(740, 560, 1, @as(f64, @floatFromInt(i + 1)));
        local.settings.?.value.agenticfs.?.enabled = enabled;
        try state.compose.bind(&f);
        const dock = restBounds(&f, pane);
        state.compose.dock_rect = dock;
        try paint(&f, dock);
        if (i == 0) {
            body = dock;
            editor = state.compose.editor_rect;
            toolbar = state.compose.perm_rect;
        }
        try t.expectEqual(body, dock);
        try t.expectEqual(editor, state.compose.editor_rect);
        try t.expectEqual(toolbar, state.compose.perm_rect);
        if (enabled) {
            const selector = state.compose.worktree_rect;
            try t.expectEqual(toolbar.y, selector.y);
            try t.expect(selector.x > toolbar.right() + 10);
            try t.expectEqual(Toolbar.height, selector.h);
            var lenses: usize = 0;
            for (c.scene.items.items) |item| {
                if (item.effect != 1 or item.blur <= 0 or item.i.rect[1] + item.i.rect[3] <= selector.y) continue;
                try t.expectEqual(c.pixels(dock), item.i.rect);
                try t.expect(item.i.color[3] < 1);
                lenses += 1;
            }
            try t.expectEqual(@as(usize, 1), lenses);
        } else {
            try t.expect(state.compose.worktree_rect.isEmpty());
        }
        _ = try c.finishFrame(false);
    }

    // Running with draft text must not render a steer toolbar button while keyboard Alt+Enter steer stays active.
    try c.beginFrame(740, 560, 1, 5);
    local.connected = true;
    local.settings.?.value.agenticfs.?.enabled = true;
    f.run = .{ .ID = "r1", .ThreadID = "view", .Runtime = "codex", .Kind = "agent", .State = "running" };
    try state.compose.bind(&f);
    try state.compose.draft().editor.setText("check changes");
    const dock = restBounds(&f, pane);
    state.compose.dock_rect = dock;
    try paint(&f, dock);
    for (c.layout.hitRegions()) |hit| {
        try t.expect(hit.id != b.id("composer.steer"));
    }
    try t.expect(try intercept(&f, .enter, .{ .alt = true }));
    try t.expectEqual(@as(usize, 1), f.actions.items.len);
    try t.expect(f.actions.items[0] == .steer_run);
    _ = try c.finishFrame(false);
}

test "remote session uses ordinary composer Enter, steer, stop and permission actions with scoped drafts" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var local = try b.Store.init(t.allocator, "local");
    defer local.deinit();
    var state = try b.WorkbenchState.init(t.allocator);
    defer state.deinit();
    try c.beginFrame(960, 720, 1, 1);
    const snapshot = b.p.Tailnet.Snapshot{
        .PeerID = "grant",
        .ThreadID = "one",
        .Threads = &.{.{ .ID = "one", .ProjectID = "p", .Runtime = "codex", .Title = "A" }},
        .Projects = &.{.{ .ID = "p", .Name = "Remote project" }},
        .Timeline = &.{
            .{ .ID = "u", .Kind = "input", .Seq = 1, .Text = "Hello" },
            .{ .ID = "a", .Kind = "assistant", .Seq = 2, .Text = "**Hello**", .Runtime = "codex" },
        },
        .Runs = &.{.{ .ThreadID = "one", .ID = "run", .State = "running", .Kind = "agent", .Runtime = "codex" }},
        .Approvals = &.{
            .{ .ThreadID = "one", .ID = "review", .RunID = "run", .State = "pending", .Summary = "Review", .Digest = "v1", .Reviewable = true },
            .{ .ThreadID = "one", .ID = "host-only", .RunID = "run", .State = "pending" },
        },
        .HasOlder = true,
    };
    state.machines = .{
        .host = .{ .peer_id = "grant", .control = true, .approve = true },
        .thread_id = "one",
        .threads = snapshot.Threads,
        .projects = snapshot.Projects,
        .conversation = try b.remote.Conversation.init(c.temp(), snapshot, 1024),
        .enabled = true,
        .ready = true,
        .can_send = true,
    };
    var f = b.Frame{ .c = c, .s = &state, .store = &local, .snap = .{} };
    var chat_store: b.Store = undefined;
    try b.remote.bind(&f, &chat_store);
    try t.expectEqualStrings("Remote project", f.project.Name);
    try t.expectEqualStrings("Hello", f.store.timeline[0].Text);
    try t.expectEqualStrings("**Hello**", f.store.timeline[1].Text);
    try t.expectEqualStrings(f.thread.ID, f.run.?.ThreadID);
    try t.expectEqual(1, f.snap.Approvals.?.len);
    try t.expect(state.machines.conversation.host_review);
    state.compose.send_on_enter = true;
    const ed = &state.compose.draft().editor;
    try ed.setText("hello");
    try t.expect(try intercept(&f, .enter, .{}));
    try t.expectEqualStrings("hello", ed.text());
    try ed.setText("steer");
    try t.expect(try intercept(&f, .enter, .{ .alt = true }));
    try f.emit(.{ .cancel_run = .{ .RunID = "run" } });
    try f.emit(.{ .decide_approval = .{ .ID = "review", .Digest = "v1", .Decision = "accept" } });
    try f.emit(.{ .load_history_to_seq = 0 });
    try f.emit(.{ .save_draft = .{ .thread_id = "one", .text = "private" } });
    try f.emit(.{ .open_link = "file:///private" });
    try f.emit(.{ .decide_approval = .{ .ID = "review", .Digest = "v1", .Decision = "acceptForSession" } });
    state.machines.ready = false;
    state.machines.can_send = false;
    try t.expect(try intercept(&f, .enter, .{}));
    try f.emit(.{ .cancel_run = .{ .RunID = "run" } });
    const actions = f.actions.items;
    try t.expectEqual(5, actions.len);
    for (actions) |action| {
        try t.expectEqualStrings("grant", action.machine.operate.peer);
        try t.expectEqualStrings("one", action.machine.operate.thread);
    }
    try t.expectEqualStrings("hello", actions[0].machine.operate.intent.send.text);
    try t.expectEqualStrings("", actions[0].machine.operate.intent.send.run);
    try t.expectEqualStrings("run", actions[1].machine.operate.intent.send.run);
    try t.expectEqualStrings("run", actions[2].machine.operate.intent.cancel);
    try t.expectEqualStrings("allow_once", actions[3].machine.operate.intent.decide.Decision);
    try t.expectEqualStrings("v1", actions[3].machine.operate.intent.decide.Digest);
    try t.expect(actions[4].machine.operate.intent == .older);

    state.machines.thread_id = "";
    state.machines.new_project = "p";
    state.machines.conversation = .{};
    state.machines.can_send = true;
    f.actions.clearRetainingCapacity();
    try b.remote.bind(&f, &chat_store);
    try t.expect(isNewSessionCanvas(&f));
    try t.expect(!hasInstallCard(&f));
    try t.expectEqual(b.remote.newDraftKey("grant", "p"), state.compose.current.?);
    try state.compose.draft().editor.setText("First message");
    try t.expect(try intercept(&f, .enter, .{}));
    try t.expectEqual(1, f.actions.items.len);
    const first = f.actions.items[0].machine.operate;
    try t.expectEqualStrings("p", first.intent.start.project);
    try t.expectEqualStrings("grant", first.peer);
    try t.expectEqualStrings("", first.thread);
    try t.expectEqualStrings("First message", first.intent.start.text);
    _ = try c.finishFrame(false);
}

fn submitMode(f: *b.Frame, force_steer: bool) !void {
    if (f.s.bot_active) return submitBot(f);
    const d = f.s.compose.draft();
    if (d.editor.composition() != null) return;
    const raw_src = std.mem.trim(u8, d.editor.text(), " \n\r\t");
    const has_ann = f.s.machines.host == null and f.s.timeline.annotations.items.items.len > 0;
    if (raw_src.len == 0 and !hasStructuredDraft(d) and !has_ann) return;
    const steer = f.run != null and force_steer;
    const run_rt = activeRunRuntime(f);
    if (steer and (!f.store.connected or !canSteer(f.run, run_rt) or draftSteerBlock(d, run_rt) != null)) return;
    if (f.s.machines.host != null) {
        // Keep the draft until the outbox confirms the durable write.
        if (steer and d.editor.text().len > 32 * 1024) return;
        return b.remote.send(f, d.editor.text(), steer);
    }
    const a = f.c.temp();
    const formatted = if (has_ann) try b.chat_annotations.formatForPrompt(a, f.s.timeline.annotations.items.items, raw_src) else try a.dupe(u8, raw_src);
    if (steer and formatted.len > 32 * 1024) return;
    const files = try a.alloc(b.p.Attachment, d.files.items.len);
    for (files, d.files.items) |*dst, file| dst.* = try copyFile(a, file);

    var delegations: ?[]const b.p.AgentMention = null;
    if (d.delegations.items.len > 0) {
        const list = try a.alloc(b.p.AgentMention, d.delegations.items.len);
        for (list, d.delegations.items) |*dst, m| dst.* = try m.toProtocol(a);
        delegations = list;
    }
    var skills: ?[]const b.p.SkillInvocation = null;
    if (d.skills.items.len > 0) {
        const list = try a.alloc(b.p.SkillInvocation, d.skills.items.len);
        for (list, d.skills.items) |*dst, sk| dst.* = try sk.toProtocol(a);
        skills = list;
    }

    if (f.store.active_thread.len == 0) {
        const chosen = selection(f);
        const cat = try models.Catalog.init(f, chosen, false);
        const eff = if (cat.find(chosen)) |row|
            composerEffort(f, row)
        else if (d.effort_pending)
            d.effort_bytes.items
        else
            f.s.last_effort;
        f.s.compose.recordResolved(chosen, eff);
    }
    const msg = b.p.TextParams{
        .ThreadID = f.store.active_thread,
        .RunID = if (f.run) |run| run.ID else "",
        .Text = formatted,
        .Attachments = if (files.len > 0) files else null,
        .Skills = skills,
        .Delegations = delegations,
    };
    try f.emit(if (steer) .{ .steer_run = msg } else .{ .send_message = msg });
    b.chat.recordLaunch(f, f.s.compose.editor_rect, formatted);
    if (d.files.items.len > 0) try d.stashExitingAttachments(d.files.items, true);
    try d.editor.setText("");
    d.dirty_draft = false;
    d.files = .empty;
    d.clearStructured();
    f.s.timeline.annotations.clear(f.s.allocator);
    _ = d.storage.reset(.free_all);
    d.hydrated = true;
    f.s.compose.chip_config_index = null;
    f.c.requestFrame();
}

const Choice = struct {
    name: []const u8,
    description: []const u8,
    path: []const u8 = "",
    host_action: []const u8 = "",
    kind: enum { agent, file, command },
    icon: w.IconId = .slash,
};

fn addChoice(a: A, items: *std.ArrayList(Choice), choice: Choice, query: []const u8) !void {
    if (choice.name.len == 0 or !b.contains(choice.name, query)) return;
    for (items.items) |existing| if (b.same(existing.name, choice.name)) return;
    try items.append(a, choice);
}

fn candidates(f: *b.Frame, tr: b.core.editor_core.Trigger) ![]const Choice {
    if (f.s.bot_active or f.s.machines.host != null) return &.{};
    var items: std.ArrayList(Choice) = .empty;
    const a = f.c.temp();
    if (tr.kind == .mention) {
        const tag = f.s.tr("Agent", "智能体");
        for (default_brands) |rt| try addChoice(a, &items, .{ .name = rt, .description = tag, .kind = .agent }, tr.query);
        for (f.s.runtimes) |rt| try addChoice(a, &items, .{ .name = models.runtimeID(rt), .description = tag, .kind = .agent }, tr.query);
        for (f.s.mention_files) |path| if (b.contains(path, tr.query)) try items.append(a, .{ .name = path, .description = f.s.tr("File", "文件"), .path = path, .kind = .file });
    } else {
        // Go commandsFor: the runtime.commands catalog when it is loaded, else
        // the probed commands while the host loads it.
        const runtime = selection(f).runtime;
        const catalog: ?[]const b.p.AgentCommand = if (f.s.runtime_commands_runtime.len > 0 and b.same(f.s.runtime_commands_runtime, runtime)) f.s.runtime_commands else null;
        if (catalog == null and runtime.len > 0) try f.emit(.{ .load_runtime_commands = runtime });
        const probed: []const b.p.AgentCommand = catalog orelse for (f.s.runtimes) |rt| {
            if (b.same(models.runtimeID(rt), runtime)) break rt.Commands orelse &.{};
        } else &.{};
        for (probed) |cmd| {
            // A probe predates project and runtime skill filtering. Wait for
            // runtime.commands before offering any skill in the picker.
            if (catalog == null and (b.same(cmd.kind, "skill") or std.ascii.endsWithIgnoreCase(cmd.path, "SKILL.md"))) continue;
            try addChoice(a, &items, .{
                .name = std.mem.trimStart(u8, std.mem.trimStart(u8, cmd.name, "/"), "$"),
                .description = b.fallback(cmd.description, cmd.argumentHint),
                .path = cmd.path,
                .host_action = cmd.hostAction,
                .kind = .command,
            }, tr.query);
        }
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

fn acceptTrigger(f: *b.Frame, tr: b.core.editor_core.Trigger, choice: Choice) !void {
    const d = f.s.compose.draft();
    const e = &d.editor;
    if (choice.kind == .command and choice.host_action.len > 0) {
        e.setSelection(tr.range.start, tr.range.end);
        try e.insertText("");
        try f.emit(.{ .invoke_host_command = .{ .action = choice.host_action, .args = "" } });
        f.s.compose.trigger_index = 0;
        _ = f.c.layout.setFocus(b.id("composer.editor"));
        f.c.requestFrame();
        return;
    }
    const value = try std.fmt.allocPrint(f.c.temp(), "{s}{s} ", .{ if (tr.kind == .mention) "@" else "/", choice.name });
    e.setSelection(tr.range.start, tr.range.end);
    try e.insertText(value);

    const a = d.editor.allocator;
    if (choice.kind == .agent) {
        var exists = false;
        for (d.delegations.items) |m| if (b.same(m.agent, choice.name)) {
            exists = true;
            break;
        };
        if (!exists) try d.delegations.append(a, try OwnedMention.init(a, choice.name, "", ""));
    } else if (choice.kind == .command and choice.path.len > 0) {
        var exists = false;
        for (d.skills.items) |sk| if (b.same(sk.name, choice.name)) {
            exists = true;
            break;
        };
        if (!exists) try d.skills.append(a, try OwnedSkill.init(a, choice.name, choice.path));
    }

    f.s.compose.trigger_index = 0;
    _ = f.c.layout.setFocus(b.id("composer.editor"));
    f.c.requestFrame();
}

pub fn tryClipboardAttachmentPasteFor(f: *b.Frame, target: b.PasteTarget) !bool {
    const s = &f.s.compose;
    if (s.clipboard_has_files) {
        s.clipboard_has_files = false;
        try f.emit(.{ .paste_clipboard_files = target });
        return true;
    }
    if (s.clipboard_has_image) {
        s.clipboard_has_image = false;
        try f.emit(.paste_clipboard_image);
        return true;
    }
    if (f.c.window) |win| {
        if (b.ui.platform.clipboardHasFiles(f.c.a, win)) {
            try f.emit(.{ .paste_clipboard_files = target });
            return true;
        }
        if (b.ui.platform.clipboardHasImage(f.c.a, win)) {
            try f.emit(.paste_clipboard_image);
            return true;
        }
    }
    return false;
}

pub fn tryClipboardImagePaste(f: *b.Frame) !bool {
    return tryClipboardAttachmentPasteFor(f, .composer);
}

pub fn pasteComposerAttachment(c: *b.C) !bool {
    return tryClipboardAttachmentPasteFor(b.Frame.get(c), .composer);
}

pub fn pasteQueueEditAttachment(c: *b.C) !bool {
    return tryClipboardAttachmentPasteFor(b.Frame.get(c), .queue_edit);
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
                    .enter, .tab => if (!mods.ctrl and !mods.super and !mods.shift and !mods.alt) {
                        try acceptTrigger(f, tr, opts[i]);
                        return true;
                    } else if (k == .enter and (mods.primary() or mods.alt)) {
                        try submitMode(f, true);
                        return true;
                    } else return false,
                    else => return false,
                }
                return true;
            }
        }
    }
    if (k == .enter and !mods.shift) {
        if (mods.alt or mods.primary()) {
            try submitMode(f, true);
            return true;
        }
        if (s.send_on_enter) {
            try submitMode(f, false);
            return true;
        }
    }
    return false;
}

fn composerPlaceholder(f: *b.Frame) []const u8 {
    if (f.s.machines.host) |host| {
        if (!host.control or f.thread.Archived) return f.s.tr("Read-only session", "此会话仅可查看");
        if (f.s.machines.offline and f.s.machines.can_send) return f.s.tr("Offline · Send when reconnected", "当前离线，恢复连接后发送");
    }
    if (f.s.bot_active) {
        return std.fmt.allocPrint(f.c.temp(), "{s}{s}{s}", .{ f.s.tr("Message ", "给 "), f.thread.Title, f.s.tr("", " 发消息") }) catch f.s.tr("Message your bot…", "给 Bot 发消息…");
    }
    if (f.run == null) return f.s.tr("Ask anything…", "想问什么都可以…");
    if (canSteer(f.run, activeRunRuntime(f))) {
        return f.s.tr("Type a message to queue or steer…", "输入下一条排队消息，或直接引导当前回合…");
    }
    return f.s.tr("Type a message to queue…", "输入下一条排队消息，当前回合结束后自动发送…");
}

pub fn sessionRefColor(p: b.ui.theme.Palette) b.ui.theme.Color {
    return if (p.dark) b.ui.theme.hex(0x6BA4FF) else b.ui.theme.hex(0x235AD1);
}

/// Project explicit cross-session markers (`【会话 · title · id】` / `【Session · title · id】`)
/// into compact inline tokens (`💬 title`) while keeping the underlying document canonical.
pub fn sessionRefTokens(c: *b.C, text: []const u8) ![]const w.InlineToken {
    if (std.mem.indexOf(u8, text, "【") == null) return &.{};
    var out: std.ArrayList(w.InlineToken) = .empty;
    var it: b.app.session_reference.SpanIterator = .{ .source = text };
    const color = sessionRefColor(c.palette);
    while (it.next()) |span| {
        try out.append(c.temp(), .{
            .start = span.start,
            .end = span.end,
            .label = span.title,
            .icon = .message_circle,
            .color = color,
            .payload = span.id,
        });
    }
    return out.items;
}

/// Resolve only a standalone clipboard ID against the local thread list.
/// Normal text, including logs containing IDs, passes through unchanged.
pub fn pasteMessage(c: *b.C, text: []const u8) ![]const u8 {
    const id = std.mem.trim(u8, text, " \r\n\t");
    if (!b.app.session_reference.validId(id)) return text;
    const f = b.Frame.get(c);
    for (f.snap.Threads orelse &.{}) |thread| {
        if (b.same(id, thread.ID)) return try b.app.session_reference.format(c.temp(), id, thread.Title, c.is_zh);
    }
    return text;
}

fn textArea(f: *b.Frame, r: b.R, toolbar_top: f32) !void {
    const c = f.c;
    const s = &f.s.compose;
    const routed = c.events.items;
    defer c.events.items = routed;
    const editor_id = b.id("composer.editor");
    // Forward secondary clicks anywhere in the upper composer dock padding into the editor context menu.
    const dock_id = b.id("composer.dock");
    for (routed) |*ev| {
        if (ev.target == dock_id and ev.input == .context) {
            const pt = ev.input.context;
            if (pt.y < toolbar_top) ev.target = editor_id;
        }
    }
    const plain = f.s.bot_active or f.s.machines.host != null;
    const options = w.EditorOptions{
        .font = .{ .px = f.s.chat_font_size },
        .borderless = true,
        .placeholder = composerPlaceholder(f),
        .placeholder_color = c.palette.text_muted,
        .read_only = if (f.s.machines.host) |host| !host.control or f.thread.Archived else false,
        .auto_grow_lines = s.editor_max_lines,
        .before_paste = if (plain) null else pasteComposerAttachment,
        .paste_text = if (plain) null else pasteMessage,
        .inline_tokens = if (plain) null else sessionRefTokens,
    };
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
    const d = s.draft();
    const result = try w.textArea(c, editor_id, r, &d.editor, options);
    if (result.changed) {
        if (!plain) {
            d.dirty_draft = true;
            d.last_edit_time = c.now;
        }
        c.requestFrame();
    }
    if (!plain and d.dirty_draft and f.thread.ID.len > 0 and c.now > d.last_edit_time and c.now - d.last_edit_time >= f.s.draft_save_debounce_sec) {
        d.dirty_draft = false;
        try f.emit(.{ .save_draft = .{ .thread_id = f.thread.ID, .text = try c.temp().dupe(u8, d.editor.text()) } });
    }
}

fn mentionMenu(f: *b.Frame, anchor: b.R) !void {
    const c = f.c;
    const s = &f.s.compose;
    const tr = s.draft().editor.activeTrigger() orelse {
        s.hidden_trigger = null;
        s.trigger_key = null;
        _ = c.state.remove(b.id("composer.suggestions.enter"));
        return;
    };
    const stamp = triggerStamp(tr);
    if (s.hidden_trigger == stamp or s.picker_open or s.effort_open or s.perm_open or s.tier_open or s.orch_open or s.worktree_open) {
        _ = c.state.remove(b.id("composer.suggestions.enter"));
        return;
    }
    const opts = try candidates(f, tr);
    if (opts.len == 0) {
        _ = c.state.remove(b.id("composer.suggestions.enter"));
        return;
    }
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
    const m_first = c.scene.items.items.len;
    const m_clips = c.scene.clips.items.len;
    const m_anim = try c.memory(b.id("composer.suggestions.enter"));
    const m_snap = c.paused() or c.instant_transition or c.serial <= 1;
    if (m_anim.tween == null) {
        m_anim.tween = .init(0, 1, 0.185, .disclosureOpen);
    } else _ = m_anim.tween.?.step(c.dt);
    if (m_snap) m_anim.tween.?.snap();
    const m_p: f32 = @floatCast(m_anim.tween.?.value);
    if (m_anim.tween.?.active) c.animate();

    try w.paintOverlayGlass(c, menu, 14, .popover);
    const sel_rel = rect(5, 5 + 36 * b.num(index - first), menu.w - 10, 36);
    const m_hl = try c.slidingHighlight(b.id("composer.suggestions.hl"), sel_rel, true);
    if (m_hl.alpha > 0.01 and !m_hl.r.isEmpty()) {
        const hl_r = rect(menu.x + m_hl.r.x, menu.y + m_hl.r.y, m_hl.r.w, m_hl.r.h);
        try b.ui.glass.paintGlassRowHighlight(c, hl_r, 9, 1, m_hl.alpha);
    }
    for (opts[first .. first + n], first..) |choice, i| {
        const row = rect(menu.x + 5, menu.y + 5 + 36 * b.num(i - first), menu.w - 10, 36);
        const hit = try c.control(w.childId(menu_key, i), row, true);
        if (hit.hovered and i != index) try c.box(row, 9, b.ui.glass.glassHoverBg(c.palette));
        const mark = rect(row.x + 9, row.y + 9, 18, 18);
        switch (choice.kind) {
            .agent => try c.runtimeBrand(choice.name, mark, null),
            .file => try c.fileIcon(choice.name, mark),
            .command => try c.icon(choice.icon, mark, c.palette.accent),
        }
        const label = try std.fmt.allocPrint(c.temp(), "{s}{s}", .{ if (tr.kind == .mention) "@" else "/", choice.name });
        const label_w = @min(row.w * (if (choice.kind == .command) @as(f32, 0.46) else 0.74), 2 + try b.textWidth(c, label, 13, .medium));
        try c.labelWeight(rect(mark.right() + 8, row.y, label_w, row.h), label, 13, .medium, c.palette.text, false);
        const x = mark.right() + 16 + label_w;
        try c.labelStyled(rect(x, row.y, @max(0, row.right() - x - 8), row.h), choice.description, .{ .px = 12, .color = c.palette.text_muted, .align_x = if (choice.kind == .command) .left else .right });
        if (hit.clicked) try acceptTrigger(f, tr, choice);
    }
    try c.label(rect(menu.x + 12, menu.bottom() - 25, menu.w - 24, 22), "↑↓ · Enter/Tab · Esc", 11, c.palette.text_muted, false);
    if (m_p < 0.999) {
        const op = std.math.clamp(m_p / 0.62, 0, 1);
        if (c.scheduler.reduce_motion) {
            c.scene.applyPoseAndOpacity(m_first, m_clips, 0, 0, 1, 1, 0, 0, op);
        } else {
            const sc: f32 = 0.945 + 0.055 * m_p;
            const above = menu.y < anchor.y;
            const dy = (1 - m_p) * (if (above) @as(f32, 4.0) else -4.0) * c.scale;
            const py = (if (above) menu.bottom() else menu.y) * c.scale;
            c.scene.applyPoseAndOpacity(m_first, m_clips, 0, dy, sc, sc, (menu.x + menu.w * 0.22) * c.scale, py, op);
        }
    }
}

fn paintStructuredChips(f: *b.Frame, r: b.R) !void {
    const c = f.c;
    const s = &f.s.compose;
    const d = s.draft();
    if (d.delegations.items.len == 0 and d.skills.items.len == 0) return;

    var x = r.x;
    var remove_agent: ?usize = null;
    var remove_skill: ?usize = null;
    for (d.delegations.items, 0..) |m, i| {
        const lbl = if (m.model.len > 0 or m.effort.len > 0)
            try std.fmt.allocPrint(c.temp(), "@{s} · {s}", .{ m.agent, b.fallback(m.model, models.effortLabel(f.s, m.effort)) })
        else
            try std.fmt.allocPrint(c.temp(), "@{s}", .{m.agent});
        const cw = @min(r.right() - x, 46 + try b.textWidth(c, lbl, 11.5, .medium));
        if (cw < 40) break;
        const chip = rect(x, r.y + 2, cw, 22);
        const key = w.childId(b.id("composer.chip.agent"), i);
        const rm_r = rect(chip.right() - 19, chip.y + 2, 18, 18);
        const rm_hit = try c.control(b.keyId(key, "x"), rm_r, true);
        const hit = try c.control(key, rect(chip.x, chip.y, @max(0, chip.w - 19), chip.h), true);
        const active = s.chip_config_open and s.chip_config_index == i;
        try b.ui.glass.paintLiquidButton(c, chip, 11, if (active) .accent_subtle else .glass, hit.hovered, hit.pressed, hit.focused or rm_hit.focused, false, 0, 0, .{});
        try c.runtimeBrand(m.agent, rect(chip.x + 6, chip.y + 4, 14, 14), null);
        try c.labelWeight(rect(chip.x + 23, chip.y, @max(0, chip.w - 43), chip.h), lbl, 11.5, .medium, b.ui.glass.buttonInk(c.palette, .glass, false), false);
        try c.icon(.x, rm_r.inset(.all(3)), if (rm_hit.hovered) c.palette.danger else c.palette.text_muted);
        if (rm_hit.clicked) remove_agent = i;
        if (hit.clicked) {
            s.chip_config_index = i;
            s.chip_config_open = !active;
            s.chip_config_anchor = chip;
            c.requestFrame();
        }
        x += cw + 5;
    }
    for (d.skills.items, 0..) |sk, i| {
        const lbl = try std.fmt.allocPrint(c.temp(), "/{s}", .{sk.name});
        const cw = @min(r.right() - x, 44 + try b.textWidth(c, lbl, 11.5, .medium));
        if (cw < 36) break;
        const chip = rect(x, r.y + 2, cw, 22);
        const key = w.childId(b.id("composer.chip.skill"), i);
        const rm_r = rect(chip.right() - 19, chip.y + 2, 18, 18);
        const rm_hit = try c.control(b.keyId(key, "x"), rm_r, true);
        try c.border(chip, 11, c.palette.surface_raised, c.palette.border_subtle, 1);
        try c.icon(.sparkles, rect(chip.x + 6, chip.y + 4, 13, 13), c.palette.accent2);
        try c.labelWeight(rect(chip.x + 22, chip.y, @max(0, chip.w - 42), chip.h), lbl, 11.5, .medium, c.palette.text, false);
        try c.icon(.x, rm_r.inset(.all(3)), if (rm_hit.hovered) c.palette.danger else c.palette.text_muted);
        if (rm_hit.clicked) remove_skill = i;
        x += cw + 5;
    }
    if (remove_agent) |idx| {
        var old = d.delegations.orderedRemove(idx);
        old.deinit(d.editor.allocator);
        if (s.chip_config_index == idx) s.chip_config_index = null;
        c.requestFrame();
    }
    if (remove_skill) |idx| {
        var old = d.skills.orderedRemove(idx);
        old.deinit(d.editor.allocator);
        c.requestFrame();
    }
}

fn chipModeModel(f: *b.Frame) ?b.p.ModelInfo {
    const s = &f.s.compose;
    const idx = s.chip_config_index orelse return null;
    const mentions = s.draft().delegations.items;
    if (idx >= mentions.len or !b.same(models.canonical(mentions[idx].agent), "codex")) return null;
    const model = mentions[idx].model;
    for (f.s.runtimes) |rt| {
        if (!b.same(models.runtimeID(rt), "codex")) continue;
        for (rt.Models orelse &.{}) |mi| {
            const matches = if (model.len > 0) b.same(model, mi.id) else mi.is_default;
            if (!matches or mi.custom_provider_id.len > 0) continue;
            return if (b.ui.effort_slider.modeHeight(mi.efforts orelse &.{}) > 0) mi else null;
        }
    }
    return null;
}

fn chipConfigContent(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    const s = &f.s.compose;
    const d = s.draft();
    const idx = s.chip_config_index orelse return;
    if (idx >= d.delegations.items.len) {
        s.chip_config_index = null;
        return;
    }
    const m = &d.delegations.items[idx];
    const p = c.palette;
    var y = r.y + 10;
    try c.runtimeBrand(m.agent, rect(r.x + 12, y, 16, 16), null);
    const title = try std.fmt.allocPrint(c.temp(), "@{s} · {s}", .{ m.agent, f.s.tr("Delegation config", "委派配置") });
    try c.labelWeight(rect(r.x + 34, y - 2, r.w - 46, 20), title, 12.5, .medium, p.text, false);
    y += 26;

    try c.labelWeight(rect(r.x + 12, y, r.w - 24, 18), f.s.tr("Thinking effort", "思考深度"), 11, .medium, p.text_muted, false);
    y += 20;
    if (chipModeModel(f)) |mi| {
        const steps = try picker.Steps.init(f, .{ .choice = .{ .runtime = "codex", .model = mi.id }, .label = mi.name, .levels = mi.efforts.? }, true);
        const height = b.ui.effort_slider.flowCapsuleHeight(true) + b.ui.effort_slider.modeHeight(steps.levels);
        const result = try b.ui.effort_slider.flowCapsuleSlider(c, b.keyId(b.id("chip.cfg.depth"), m.id), rect(r.x + 12, y, r.w - 24, height), .{
            .levels = steps.levels,
            .labels = steps.labels,
            .runtime = "codex",
            .compact = true,
            .current_index = steps.index(m.effort) orelse 0,
            .mode_label = f.s.tr("Persistent mode", "持续模式"),
        });
        if (result.changed) {
            try m.setEffort(d.editor.allocator, steps.levels[result.index]);
            c.requestFrame();
        }
        y += height + 8;
    } else {
        const efforts = [_][]const u8{ "", "low", "medium", "high", "max" };
        var ex = r.x + 12;
        for (efforts, 0..) |ef, ei| {
            const lbl = models.effortLabel(f.s, ef);
            const ew = 14 + try b.textWidth(c, lbl, 11, .medium);
            if (ex + ew > r.right() - 10) break;
            const er = rect(ex, y, ew, 22);
            const active = b.same(m.effort, ef);
            const hit = try c.control(w.childId(b.id("chip.cfg.effort"), ei), er, true);
            try b.ui.glass.paintLiquidButton(c, er, 11, if (active) .accent_subtle else .subtle, hit.hovered, hit.pressed, hit.focused, false, 0, 0, .{});
            try c.labelWeight(er, lbl, 11, if (active) .semibold else .medium, b.ui.glass.buttonInk(p, .subtle, false), true);
            if (hit.clicked) {
                try m.setEffort(d.editor.allocator, ef);
                c.requestFrame();
            }
            ex += ew + 4;
        }
        y += 30;
    }

    try c.labelWeight(rect(r.x + 12, y, r.w - 24, 18), f.s.tr("Model override", "指定模型"), 11, .medium, p.text_muted, false);
    y += 20;
    var found_any = false;
    for (f.s.runtimes) |rt| {
        if (!b.same(models.runtimeID(rt), models.canonical(m.agent))) continue;
        for (rt.Models orelse &.{}, 0..) |mi, k| {
            if (!models.modelUsableForRuntime(f, rt, mi)) continue;
            if (y + 26 > r.bottom() - 8) break;
            found_any = true;
            const mr = rect(r.x + 8, y, r.w - 16, 24);
            const active = b.same(m.model, mi.id);
            const hit = try c.control(w.childId(b.id("chip.cfg.model"), k), mr, true);
            if (active) {
                const lens = try c.liquidPill(b.id("chip.cfg.model.lens"), k, rect(0, mr.y - r.y, mr.w, mr.h), false, 0.05, c.focus_visible);
                var pill = lens.bounds;
                pill.x += mr.x;
                pill.y += r.y;
                try lens.paint(c, pill, 6, 1);
            } else if (hit.hovered) try c.box(mr, 6, p.surface_hover);
            try c.labelWeight(rect(mr.x + 8, mr.y, mr.w - 28, mr.h), b.fallback(mi.name, mi.id), 11.5, if (active) .medium else .regular, p.text, false);
            if (active) try c.icon(.check, rect(mr.right() - 18, mr.y + 5, 13, 13), p.accent);
            if (hit.clicked) {
                try m.setModel(d.editor.allocator, if (active) "" else mi.id);
                if (b.same(m.effort, "persistent")) try m.setEffort(d.editor.allocator, "");
                c.requestFrame();
            }
            y += 26;
        }
        break;
    }
    if (!found_any) {
        try c.label(rect(r.x + 12, y, r.w - 24, 22), f.s.tr("Uses runtime default model", "使用运行时默认模型"), 11.5, p.text_subtle, false);
    }
}

fn cycleRoleModel(options: []const []const u8, current: []const u8, previous: bool) []const u8 {
    for (options, 0..) |mid, i| {
        if (std.ascii.eqlIgnoreCase(mid, current)) return options[if (previous) (i + options.len - 1) % options.len else (i + 1) % options.len];
    }
    return if (options.len > 0) options[0] else current;
}

fn roleRow(catalog: models.Catalog, selected: b.Model, mid: []const u8) models.Row {
    var choice = selected;
    choice.model = mid;
    if (mid.len == 0) return .{ .choice = choice, .label = "" };
    // MyGo uses the runtime ladder only before this role model is discovered.
    return catalog.find(choice) orelse .{ .choice = choice, .label = mid, .levels = &.{ "low", "medium", "high", "xhigh", "max" }, .default_effort = "low" };
}

test "orchestrator cycles all role candidates and resolves effort on the next model" {
    const t = std.testing;
    const list = [_][]const u8{ "one", "two", "three", "four", "five", "six" };
    try t.expectEqualStrings("six", cycleRoleModel(&list, "one", true));
    try t.expectEqualStrings("one", cycleRoleModel(&list, "SIX", false));
    try t.expectEqualStrings("one", cycleRoleModel(&list, "removed", true));

    var catalog = models.Catalog{ .a = t.allocator };
    defer catalog.groups.deinit(t.allocator);
    const group = try catalog.groups.addOne(t.allocator);
    group.* = .{ .key = 0, .name = "AGY", .provider_id = "agy", .custom = false };
    defer group.rows.deinit(t.allocator);
    const selected = b.Model{ .runtime = "agy", .model = "orchestrator" };
    try group.rows.append(t.allocator, .{ .choice = .{ .runtime = "agy", .model = "one" }, .label = "One", .levels = &.{ "low", "ultra" }, .default_effort = "ultra" });
    try group.rows.append(t.allocator, .{ .choice = .{ .runtime = "agy", .model = "two" }, .label = "Two" });
    try t.expectEqualStrings("ultra", roleRow(catalog, selected, "one").effort("high"));
    try t.expectEqualStrings("", roleRow(catalog, selected, "two").effort("ultra"));
}

fn orchPopoverContent(c: *b.C, r: b.R) !void {
    const f = b.Frame.get(c);
    const d = f.s.compose.draft();
    const p = c.palette;
    const selected = selection(f);
    const catalog = try models.Catalog.init(f, selected, true);
    const current = catalog.find(selected);
    const opts = try orchestratorRoles(f, current);
    const planners = opts.planners orelse &.{};
    const executors = opts.executors orelse &.{};
    var cfg = activeOrchestrator(f, opts);

    var y = r.y + 10;
    try c.icon(.layers, rect(r.x + 12, y + 1, 15, 15), p.accent);
    try c.labelWeight(rect(r.x + 32, y - 1, r.w - 44, 20), f.s.tr("AGY Orchestrator Deck", "AGY 编排器配置"), 13, .semibold, p.text, false);
    y += 28;

    const roles = [_]struct { title_en: []const u8, title_zh: []const u8, list: []const []const u8, is_planner: bool }{
        .{ .title_en = "Planner", .title_zh = "规划模型 (Planner)", .list = planners, .is_planner = true },
        .{ .title_en = "Executor", .title_zh = "执行模型 (Executor)", .list = executors, .is_planner = false },
    };
    var changed = false;
    for (roles, 0..) |role, ri| {
        const mid = if (role.is_planner) &cfg.planner_model else &cfg.executor_model;
        const level = if (role.is_planner) &cfg.planner_effort else &cfg.executor_effort;
        const cur = roleRow(catalog, selected, mid.*);
        try c.labelWeight(rect(r.x + 12, y, r.w - 24, 18), f.s.tr(role.title_en, role.title_zh), 11.5, .medium, p.text_muted, false);
        y += 20;

        const selector = rect(r.x + 12, y, r.w - 24, 24);
        try c.border(selector, 7, p.surface, p.border_subtle, 1);
        const can_cycle = role.list.len > 1;
        var delta: ?bool = null;
        for ([_]bool{ true, false }, 0..) |previous, i| {
            const arrow = rect(if (previous) selector.x else selector.right() - 24, y, 24, 24);
            const hit = try c.control(w.childId(b.id("orch.model"), ri * 16 + i), arrow, can_cycle);
            if (can_cycle and hit.hovered) try c.box(arrow, 6, p.surface_hover);
            try c.icon(if (previous) .chevron_left else .chevron_right, arrow.inset(.all(5)), if (can_cycle) p.text else p.text_subtle);
            if (can_cycle and hit.clicked) delta = previous;
        }
        const center = selector.inset(.symmetric(24, 0));
        const center_hit = try c.control(w.childId(b.id("orch.model"), ri * 16 + 2), center, can_cycle);
        if (can_cycle and center_hit.clicked) delta = false;
        var label_r = center;
        if (can_cycle) {
            const idx = for (role.list, 0..) |candidate, i| {
                if (std.ascii.eqlIgnoreCase(candidate, mid.*)) break i + 1;
            } else @as(usize, 0);
            const position = try std.fmt.allocPrint(c.temp(), "{d}/{d}", .{ idx, role.list.len });
            const pw = try b.textWidth(c, position, 10.5, .medium);
            label_r.w = @max(0, center.w - pw - 8);
            try c.labelWeight(rect(center.right() - pw - 4, y, pw, center.h), position, 10.5, .medium, p.text_muted, true);
        }
        try c.labelWeight(label_r, cur.label, 12, .medium, p.text, true);
        if (delta) |previous| {
            mid.* = cycleRoleModel(role.list, mid.*, previous);
            changed = true;
        }

        const row = roleRow(catalog, selected, mid.*);
        level.* = row.effort(level.*);
        const steps = try picker.Steps.init(f, row, false);
        y += 28;
        if (steps.levels.len == 0) {
            try c.label(rect(selector.x, y, selector.w, 20), models.effortLabel(f.s, ""), 10.5, p.text_muted, true);
        } else {
            const gap: f32 = 4;
            const n = b.num(steps.levels.len);
            const ew = @max(0, (selector.w - gap * @max(@as(f32, 0), n - 1)) / n);
            for (steps.levels, steps.labels, 0..) |ef, label, i| {
                const er = rect(selector.x + b.num(i) * (ew + gap), y, ew, 22);
                const active = b.same(level.*, ef);
                const hit = try c.control(w.childId(w.childId(b.id("orch.effort"), ri), i), er, true);
                try b.ui.glass.paintLiquidButton(c, er, er.h * 0.5, if (active) .accent_subtle else .subtle, hit.hovered, hit.pressed, hit.focused, false, 0, 0, .{});
                try c.labelWeight(er, label, 10.5, if (active) .semibold else .medium, b.ui.glass.buttonInk(p, .subtle, false), true);
                if (hit.clicked) {
                    level.* = ef;
                    changed = true;
                }
            }
        }
        y += 28;
    }

    if (changed) {
        const a = d.editor.allocator;
        try setOwnedBytes(a, &d.orch_planner_model, cfg.planner_model);
        try setOwnedBytes(a, &d.orch_planner_effort, cfg.planner_effort);
        try setOwnedBytes(a, &d.orch_executor_model, cfg.executor_model);
        try setOwnedBytes(a, &d.orch_executor_effort, cfg.executor_effort);
        d.orch_pending = true;
        try f.emit(.{ .set_orchestrator = .{
            .thread_id = f.thread.ID,
            .config = .{
                .planner_model = try c.temp().dupe(u8, cfg.planner_model),
                .planner_effort = try c.temp().dupe(u8, cfg.planner_effort),
                .executor_model = try c.temp().dupe(u8, cfg.executor_model),
                .executor_effort = try c.temp().dupe(u8, cfg.executor_effort),
            },
        } });
        c.requestFrame();
    }
}

pub fn selectRow(f: *b.Frame, row: models.Row, explicit_effort: ?[]const u8) !void {
    const s = &f.s.compose;
    const prev = selection(f);
    const changing = !row.matches(prev);
    const switching_runtime = changing and !b.same(models.canonical(prev.runtime), models.canonical(row.choice.runtime));
    const inherited = (try savedEffort(f, row)) orelse b.fallback(s.draft().effort_bytes.items, f.thread.Effort);
    const level = explicit_effort orelse try rowEffort(f, row);
    const switching_mode = b.same(level, "persistent") or b.same(inherited, "persistent") or b.same(s.draft().effort_bytes.items, "persistent") or b.same(f.s.last_effort, "persistent");
    const set_level = explicit_effort != null or (changing and (switching_mode or (inherited.len != 0 and level.len != 0 and !b.same(inherited, level))));
    if (changing) {
        try s.draft().setModel(row.choice);
        s.draft().effort_bytes.clearRetainingCapacity();
        s.draft().effort_pending = false;
        if (switching_runtime and f.thread.ID.len > 0) s.draft().perm_bytes.clearRetainingCapacity();
    }
    s.picker.remember(modelKey(row.choice));
    try f.emit(.{ .select_model = row.choice });
    if (set_level) try chooseEffort(f, level);
    f.c.requestFrame();
}

pub fn chooseEffort(f: *b.Frame, level: []const u8) !void {
    const d = f.s.compose.draft();
    const owned = try f.c.temp().dupe(u8, level);
    try setOwnedBytes(f.s.allocator, &d.effort_bytes, owned);
    d.effort_pending = true;
    try f.emit(.{ .select_effort = owned });
    f.c.requestFrame();
}

const RichMenuItem = struct {
    icon: w.IconId,
    title: []const u8,
    subtitle: []const u8,
    tint: ?b.ui.theme.Color = null,
};

fn paintRichMenu(
    c: *b.C,
    menu_id: u64,
    anchor: b.R,
    width: f32,
    items: []const RichMenuItem,
    selected: usize,
    open: *bool,
) !?usize {
    if (items.len == 0) {
        open.* = false;
        return null;
    }
    const trap = b.keyId(menu_id, "backdrop");
    if (open.*) for (c.events.items) |ev| {
        if ((ev.target == trap and (ev.input == .down or ev.input == .context)) or
            (c.layout.focus_trap == trap and ev.input == .key and ev.input.key.code == .escape))
        {
            open.* = false;
            c.requestFrame();
            break;
        }
    };
    const trans = try w.CornerTransition.sampleMode(c, menu_id, open.*, .stretch) orelse return null;
    const row_h: f32 = 42;
    const pop_w = @min(width, @max(120, c.viewport.w - 12));
    const pop_h = @min(12 + row_h * b.num(items.len), @max(60, c.viewport.h - 12));
    const placed = placement.placePopover(
        .{ .x = anchor.x, .y = anchor.y, .w = anchor.w, .h = anchor.h },
        .{ pop_w, pop_h },
        .{ .x = c.viewport.x, .y = c.viewport.y, .w = c.viewport.w, .h = c.viewport.h },
        .top_start,
        10,
    ).rect;
    const pop = rect(placed.x, placed.y, placed.w, placed.h);
    const dir: f32 = if (pop.y + pop.h * 0.5 < anchor.y + anchor.h * 0.5) -1 else 1;
    w.CornerTransition.recordStretchDir(c, menu_id, dir);
    const events = c.events;
    if (!open.*) c.events = .empty;
    defer c.events = events;
    try c.pushOverlay(if (open.*) trap else null, false);
    defer c.popOverlay();
    c.layer.interactive = open.*;
    if (open.*) {
        try c.region(trap, c.viewport, false, .default);
        try c.region(menu_id, pop, false, .default);
    }
    const panel_r: f32 = 22;
    const geom = trans.stretchGeometry(c, anchor, pop, panel_r);
    if (geom.panel_alpha > 0.01 and geom.live_panel.w > 6 and geom.live_panel.h > 6) {
        const glass_first = c.scene.items.items.len;
        const glass_clip = c.scene.clips.items.len;
        if (geom.animating) {
            const env_x = @min(anchor.x, pop.x);
            const env_y = @min(anchor.y, pop.y);
            const env = rect(env_x, env_y, @max(anchor.right(), pop.right()) - env_x, @max(anchor.bottom(), pop.bottom()) - env_y);
            try b.ui.glass.paintOverlayGlassAnchored(c, geom.live_panel, geom.live_radius, env, .dropdown);
        } else {
            try b.ui.glass.paintOverlayGlass(c, geom.live_panel, geom.live_radius, .dropdown);
        }
        if (geom.panel_alpha < 0.999) {
            c.scene.applyPoseAndOpacity(glass_first, glass_clip, 0, 0, 1, 1, 0, 0, geom.panel_alpha);
        }
        if (geom.neck_strength > 0.02) {
            try c.refraction.gooeyNeck(c, geom.live_trigger, geom.live_panel, geom.neck_strength, geom.live_trigger.h * 0.5, geom.live_radius);
        }
        var pick_down = false;
        var pick_at: @TypeOf(c.pointer) = .{ .x = geom.live_panel.x + geom.live_panel.w * 0.5, .y = geom.live_panel.y + geom.live_panel.h * 0.5 };
        for (c.events.items) |ev| {
            if (ev.input == .down and pop.contains(ev.input.down)) {
                pick_down = true;
                pick_at = ev.input.down;
                break;
            }
        }
        const pop_light = try w.liquid.surfaceLight(c, b.keyId(menu_id, "pick"), geom.live_panel, pick_down, c.pressed != null and pop.contains(c.pointer), pick_at, true);
        if (pop_light.active()) try b.ui.glass.paintPressLight(c, geom.live_panel, geom.live_radius, pop_light);
    }

    const p = c.palette;
    var hover_target: ?b.R = null;
    if (open.*) for (items, 0..) |_, i| {
        if (i != selected and c.hovered == w.childId(menu_id, i)) {
            hover_target = rect(6, 6 + row_h * b.num(i), pop.w - 12, row_h);
            break;
        }
    };
    const hl = try c.slidingHighlight(b.keyId(menu_id, "hl"), hover_target, c.focus_visible);

    var chosen: ?usize = null;
    var row_hits: [16]w.Interaction = @splat(.{});
    for (items, 0..) |_, i| {
        const row_r = rect(pop.x + 6, pop.y + 6 + row_h * b.num(i), pop.w - 12, row_h);
        const key = w.childId(menu_id, i);
        const hit = if (open.*) try c.control(key, row_r, true) else w.Interaction{};
        if (i < row_hits.len) row_hits[i] = hit;
        if (hit.clicked) {
            chosen = i;
            open.* = false;
        }
    }
    if (trans.list_out > 0.01 and geom.panel_alpha > 0.05) {
        const clip_box = geom.live_panel.inset(.all(2));
        if (clip_box.w > 4 and clip_box.h > 4) {
            const list_first = c.scene.items.items.len;
            const list_clip = c.scene.clips.items.len;
            if (geom.animating) try c.scene.pushClip(c.pixels(clip_box), @max(0, geom.live_radius - 2) * c.scale);
            defer if (geom.animating) c.scene.popClip() catch unreachable;
            if (hl.alpha > 0.01 and !hl.r.isEmpty()) {
                const hl_r = rect(pop.x + hl.r.x, pop.y + hl.r.y, hl.r.w, hl.r.h);
                try b.ui.glass.paintLiquidMenuHighlight(c, hl_r, 16, 0, hl.alpha);
            }
            for (items, 0..) |item, i| {
                const row_r = rect(pop.x + 6, pop.y + 6 + row_h * b.num(i), pop.w - 12, row_h);
                const hit = if (i < row_hits.len) row_hits[i] else w.Interaction{};
                const row_first = c.scene.items.items.len;
                const row_clip = c.scene.clips.items.len;
                const is_sel = i == selected;
                const accent = item.tint orelse p.accent;
                if (is_sel) try b.ui.glass.paintGlassRowHighlight(c, row_r, 16, 1, 1);
                if (hit.focused and c.focus_visible) try c.border(row_r, 16, @splat(0), p.focus, 1);
                const icon_ink = if (item.tint) |t| t else if (is_sel) p.accent else p.text;
                const title_ink = if (item.tint) |t| t else p.text;
                try c.icon(item.icon, rect(row_r.x + 11, row_r.y + 13.5, 15, 15), icon_ink);
                try c.labelWeight(rect(row_r.x + 35, row_r.y + 5, @max(0, row_r.w - 60), 17), item.title, 12.5, .medium, title_ink, false);
                try c.label(rect(row_r.x + 35, row_r.y + 22, @max(0, row_r.w - 60), 15), item.subtitle, 10.5, p.text_subtle, false);
                if (is_sel) try c.icon(.check, rect(row_r.right() - 23, row_r.y + 14, 14, 14), accent);
                trans.applyRow(c, pop, anchor, i, items.len, row_first, row_clip);
            }
            if (trans.list_out < 0.999 or @abs(geom.list_ride_y) > 0.05) {
                c.scene.applyPoseAndOpacity(list_first, list_clip, 0, geom.list_ride_y * c.scale, 1, 1, 0, 0, trans.list_out);
            }
        }
    }
    if (chosen != null) {
        c.layer.interactive = false;
        c.requestFrame();
    }
    return chosen;
}

fn tooltipDelayed(c: *b.C, anchor: b.R, text: []const u8, delay: f64) !void {
    const elapsed = c.now - c.hover_since;
    if (elapsed >= delay) {
        try w.tooltip(c, anchor, text);
    } else {
        c.scheduleWake(delay - elapsed);
    }
}

pub fn drawTnumLabel(c: *b.C, r: b.R, text: []const u8, px: f32, weight: b.ui.text.FontWeight, mono: bool, color: b.ui.theme.Color) !void {
    if (text.len == 0 or r.isEmpty()) return;
    const q = c.pixels(r);
    var lines_ref = try c.text.layoutLinesReadOnly(c.temp(), text, .{ .px = px * c.scale, .weight = weight, .mono = mono, .tnum = true }, q[2], .none, true);
    defer lines_ref.deinit();
    const lines = lines_ref.get();
    try lines.emitGlyphs(c.scene, q[0], q[1] + (q[3] - lines.line_height) / 2, color);
}

fn effortGaugeRatio(f: *b.Frame, row: models.Row, active_level: []const u8) !struct { ratio: f32, ultra: bool } {
    var count: usize = 0;
    var active_idx: ?usize = null;
    const effective = if (active_level.len > 0) active_level else try rowEffort(f, row);
    for (row.levels) |lvl| {
        if (models.isDefault(lvl) or b.same(lvl, "persistent")) continue;
        if (b.same(lvl, effective)) active_idx = count;
        count += 1;
    }
    if (count == 0) return .{ .ratio = 0.5, .ultra = false };
    const idx = active_idx orelse (count / 2);
    const ratio = std.math.clamp(@as(f32, @floatFromInt(idx + 1)) / @as(f32, @floatFromInt(count)), 0.26, 1.0);
    return .{ .ratio = ratio, .ultra = b.same(effective, "ultra") };
}

/// The last circle always occupies one slot. A second circle and the
/// steer pill borrow space from the model group as the draft changes.
const ActionStrip = struct {
    const Pose = struct {
        stop: f32 = 0,
        pair: f32 = 0,
        steer: f32 = 0,
        ready: f32 = 0,

        fn between(a: Pose, z: Pose, t: f32) Pose {
            if (t >= 1) return z;
            var result: Pose = undefined;
            inline for (.{ "stop", "pair", "steer", "ready" }) |field| {
                @field(result, field) = @field(a, field) + (@field(z, field) - @field(a, field)) * t;
            }
            return result;
        }

        fn circles(v: Pose, end: f32, y: f32) struct { send: b.R, stop: b.R } {
            // The diameters always add up to exactly the occupied space.
            const send = Toolbar.height * std.math.clamp(1 - v.stop + v.pair, 0, 1);
            const stop = Toolbar.height * v.stop;
            return .{
                .send = rect(end - send, y + (Toolbar.height - send) / 2, send, send),
                .stop = rect(end - send - Toolbar.gap * v.pair - stop, y + (Toolbar.height - stop) / 2, stop, stop),
            };
        }
    };
    from: Pose = .{},
    to: Pose = .{},
    motion: ?b.core.motion.Tween = null,

    fn sample(self: *ActionStrip, c: *b.C, running: bool, ready: bool, steer: bool) Pose {
        const target = Pose{
            .stop = if (running) 1 else 0,
            .pair = if (running and ready) 1 else 0,
            .steer = if (steer) 1 else 0,
            .ready = if (ready) 1 else 0,
        };
        if (self.motion == null or c.instant_transition or c.scheduler.reduce_motion or c.paused()) {
            self.* = .{ .from = target, .to = target, .motion = .init(1, 1, 0, .linear) };
            return target;
        }
        const tw = &self.motion.?;
        const changed = !std.meta.eql(target, self.to);
        if (changed) {
            self.from = Pose.between(self.from, self.to, @floatCast(tw.value));
            self.to = target;
            const expand = target.pair + target.steer > self.from.pair + self.from.steer;
            tw.* = .init(0, 1, if (expand) 0.255 else 0.195, .{ .cubicBezier = .{ .x1 = 0.27, .y1 = 0.06, .x2 = 0.22, .y2 = 1 } });
        }
        if (tw.step(if (changed) @min(c.dt, 1.0 / 60.0) else c.dt)) c.animate();
        return Pose.between(self.from, self.to, @floatCast(tw.value));
    }
};

pub fn toolbarInk(p: b.ui.theme.Palette) w.Color {
    return b.ui.theme.fade(b.ui.glass.buttonInk(p, .subtle, false), 0.82);
}

// Use the same capsule for hit testing, shadows, hover, focus and clipping.
// Only the width of a labelled action varies.
const Toolbar = struct {
    const height = w.ControlMetrics.dock;
    const radius = height / 2;
    const gap = w.ControlMetrics.glass_gap;
    const icon_size: f32 = 15;
    const stop_size: f32 = 9;

    fn button(x: f32, y: f32, width: f32) b.R {
        return rect(x, y, width, height);
    }

    fn glyph(r: b.R, x: f32, size: f32) b.R {
        return rect(x, r.y + (r.h - size) / 2, size, size);
    }

    fn centered(r: b.R, size: f32) b.R {
        return glyph(r, r.x + (r.w - size) / 2, size);
    }

    fn surface(c: *b.C, r: b.R, hit: w.Interaction, press: w.ButtonPress) !void {
        press.trackPointer(c, r);
        try b.ui.glass.paintHoverLiquidButton(
            c,
            r,
            radius,
            .subtle,
            hit.hovered,
            hit.pressed,
            hit.focused,
            false,
            false,
            press.hover,
            press.lean(c, r),
            std.math.clamp(press.amount, 0, 1),
            press.light,
        );
    }

    const tool_gap: f32 = 2;
    const workspace_div_space: f32 = 14; // 5 gap + 1 hairline + 8 gap
    const label_pad: f32 = 20 + icon_size + 5;
    fn menu(c: *b.C, r: b.R, icon: w.IconId, label: []const u8, ink: w.Color, key: u64, open: ?bool) !void {
        if (r.w <= height + 0.5) return c.icon(icon, centered(r, icon_size), ink);
        const pad_x: f32 = 10;
        const inner = r.inset(.symmetric(@min(pad_x, r.w * 0.25), 0));
        const gap_l: f32 = 5;
        const gap_r: f32 = if (open == null) 0 else 4;
        const chev_w: f32 = if (open == null) 0 else 10;
        const avail_tw = @max(0, inner.w - icon_size - gap_l - gap_r - chev_w);
        const tw = @min(avail_tw, try b.textWidth(c, label, 12, .medium));
        const content_w = icon_size + gap_l + tw + gap_r + chev_w;
        const start_x = inner.x + @max(0, (inner.w - content_w) * 0.5);
        try c.icon(icon, glyph(r, start_x, icon_size), ink);
        try c.labelWeight(rect(start_x + icon_size + gap_l, r.y, @min(avail_tw, tw + 1), r.h), label, 12, .medium, ink, false);
        const expanded = open orelse return;
        const turn = try c.tweenInteractive(key, if (expanded) 1 else 0, 0.16, .easeOut);
        try b.live_shimmer.paintDownChevron(c, glyph(r, start_x + icon_size + gap_l + tw + gap_r, chev_w), turn, ink);
    }

    // Reserve each control's hit target before fitting long model or workspace names.
    // Compact menus keep their icon, tooltip and popup anchor on narrow panes.
    const Layout = struct { tier: f32, perm: f32, workspace: f32, model: f32, option: f32 };

    fn fit(available: f32, tier: f32, perm: f32, workspace: f32, model: f32, option: f32) Layout {
        var sizes = Layout{
            .tier = tier,
            .perm = perm,
            .workspace = workspace,
            .model = @min(model, 200),
            .option = option,
        };
        const left_gaps: f32 = tool_gap * @as(f32, if (tier > 0) 2 else 1);
        const ws_fixed: f32 = if (workspace > 0) workspace_div_space else 0;
        const opt_sep: f32 = if (option > 0) 1 else 0;
        const fixed = height + left_gaps + ws_fixed + gap + opt_sep;
        const room = available - fixed;
        if (tier > 0 and tier + perm + workspace + sizes.model + option > room) sizes.tier = height;
        if (sizes.tier + perm + workspace + sizes.model + option > room) sizes.perm = height;
        if (workspace > 0) {
            const ws_room = room - sizes.tier - sizes.perm - sizes.model - sizes.option;
            if (workspace > ws_room) {
                sizes.workspace = if (ws_room >= 64) ws_room else height;
            }
        }
        const capsule_space = room - sizes.tier - sizes.perm - sizes.workspace;
        if (option > 0 and option + height > capsule_space) sizes.option = height;
        sizes.model = @max(height, @min(sizes.model, capsule_space - sizes.option));
        return sizes;
    }
};

fn drawTestComposer(c: *b.C, area: b.R) !void {
    const frame = b.Frame.get(c);
    frame.actions = .empty;
    try frame.s.compose.bind(frame);
    try paint(frame, area);
}

test "six videos reserve their painted rows on both sides of the dock wrap boundary" {
    const t = std.testing;
    for ([_]u32{ 628, 630 }) |width| {
        var store = try b.Store.init(t.allocator, "");
        defer store.deinit();
        var work = try b.WorkbenchState.init(t.allocator);
        defer work.deinit();
        const tester = try b.ui.tester.Tester.init(t.allocator, width, 300, false);
        defer tester.deinit();
        var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
        tester.setView(drawTestComposer, &f);
        try tester.frame();
        for (0..6) |index| {
            var buf: [64]u8 = undefined;
            const path = try std.fmt.bufPrint(&buf, if (std.fs.path.sep == '/') "/tmp/clip{d}.mp4" else "C:\\clip{d}.mp4", .{index});
            try work.compose.addAttachment(.{ .name = "clip.mp4", .path = path });
        }
        try tester.advance(16);
        try tester.advance(400);
        const last = for (tester.ctx.layout.hitRegions()) |hit| {
            if (hit.id == w.childId(b.id("attachment"), 5)) break hit.rect;
        } else return error.MissingControl;
        const expected: f32 = if (width == 628) 128 else 68;
        try t.expectEqual(expected, attachmentTargetHeight(&f, work.compose.draft().files.items, @floatFromInt(width)));
        try t.expect(last.bottom() <= work.compose.editor_rect.y);
        try t.expect(last.right() <= @as(f32, @floatFromInt(width)) - 12);
    }
}

test "playing a draft video preserves the attachment and its remove button never plays it" {
    const t = std.testing;
    var store = try b.Store.init(t.allocator, "");
    defer store.deinit();
    var work = try b.WorkbenchState.init(t.allocator);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(t.allocator, 740, 235, false);
    defer tester.deinit();
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    tester.setView(drawTestComposer, &f);
    try tester.frame();
    try work.compose.addAttachment(.{ .name = "clip.mp4", .path = if (std.fs.path.sep == '/') "/tmp/clip.mp4" else "C:\\clip.mp4" });
    tester.ctx.requestFrame();
    try tester.advance(16);
    try tester.advance(400);
    const key = w.childId(b.id("attachment"), 0);
    for ([_]u64{ key, b.keyId(key, "remove") }, 0..) |id, index| {
        const r = for (tester.ctx.layout.hitRegions()) |hit| {
            if (hit.id == id) break hit.rect.intersect(hit.clip);
        } else return error.MissingControl;
        const x = r.x + r.w / 2;
        const y = r.y + r.h / 2;
        try t.expectEqual(id, tester.hitIdAt(x, y).?);
        try tester.click(x, y);
        try tester.advance(16);
        try t.expectEqual(1 - index, work.compose.draft().files.items.len);
        try t.expectEqual(1 - index, f.actions.items.len);
        if (index == 0) try t.expect(f.actions.items[0] == .play_video);
    }
}

test "composer edge and secondary text remain visible on plain canvases in every theme" {
    const t = std.testing;
    const theme = b.ui.theme;
    const prior = theme.system_high_contrast;
    defer theme.system_high_contrast = prior;
    theme.system_high_contrast = false;
    const View = struct {
        fn draw(c: *b.C, area: b.R) !void {
            try c.box(area, 0, c.palette.canvas);
            try b.ui.glass.paintFloatingSurface(c, rect(16, 16, 288, 118), 14, false, .composer);
        }
        fn center(pixels: []const u8, y: usize) w.Color {
            const i = (y * 320 + 160) * 4;
            return theme.rgb(pixels[i + 2], pixels[i + 1], pixels[i]);
        }
    };
    const tester = try b.ui.tester.Tester.init(t.allocator, 320, 150, true);
    defer tester.deinit();
    tester.setView(View.draw, null);
    for (std.enums.values(theme.Preset)) |preset| {
        for ([_]bool{ false, true }) |dark| {
            const p = theme.palette(preset, dark);
            tester.ctx.palette = p;
            try tester.advance(16);
            const pixels = try tester.readbackBGRA(t.allocator);
            defer t.allocator.free(pixels);
            const face = View.center(pixels, 75);
            try t.expect(theme.contrastRatio(p.text_muted, face) >= 4.5);
            try t.expect(theme.contrastRatio(toolbarInk(p), face) >= 7);
            // The upper edge gets the least separation from the downward shadow.
            if (!dark) try t.expect(theme.contrastRatio(View.center(pixels, 15), View.center(pixels, 17)) >= 1.08);
        }
    }
}

test "composer effort gauge and quick config use identical gradients across themes" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var store = try b.Store.init(t.allocator, "");
    defer store.deinit();
    var work = try b.WorkbenchState.init(t.allocator);
    defer work.deinit();
    var f = b.Frame{ .c = c, .s = &work, .store = &store, .snap = .{} };
    const row = models.Row{ .choice = .{ .runtime = "codex", .model = "gpt" }, .label = "GPT", .levels = &.{ "low", "max", "ultra" } };
    c.scheduler.reduce_motion = true;
    for (std.enums.values(b.ui.theme.Preset)) |preset| {
        for ([_]bool{ false, true }) |dark| {
            c.palette = b.ui.theme.palette(preset, dark);
            for (row.levels, 0..) |level, index| {
                try c.beginFrame(320, 140, 1, 1);
                _ = try b.ui.effort_slider.flowCapsuleSlider(c, 42, rect(10, 10, 260, 60), .{
                    .runtime = row.choice.runtime,
                    .levels = row.levels,
                    .current_index = index,
                });
                const split = c.scene.items.items.len;
                _ = try paintUnifiedCapsule(&f, Toolbar.button(10, 80, 220), 130, 89, row.choice, row, row.label, true, false, level, level, "");
                const popup = for (c.scene.items.items[0..split]) |item| {
                    if (item.stops_len == 3 and item.i.rect[3] == 20) break item.stops_start;
                } else return error.MissingSliderFill;
                const gauge = for (c.scene.items.items[split..]) |item| {
                    if (item.stops_len == 3 and item.i.rect[3] == 4.5) break item.stops_start;
                } else return error.MissingGaugeFill;
                const stops = c.scene.stops.items;
                try t.expectEqualSlices(b.ui.scene.Stop, stops[popup..][0..3], stops[gauge..][0..3]);
            }
        }
    }
}

test "remote permissions expose host policy and read-only state without opening the local menu" {
    const t = std.testing;
    var store = try b.Store.init(t.allocator, "");
    defer store.deinit();
    var work = try b.WorkbenchState.init(t.allocator);
    defer work.deinit();
    const tester = try b.ui.tester.Tester.init(t.allocator, 900, 200, false);
    defer tester.deinit();
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    tester.setView(drawTestComposer, &f);
    work.machines.host = .{ .peer_id = "host", .control = true };
    try tester.frame();
    try t.expectEqualStrings("Host policy", permissionDisplay(&f).label);
    try t.expectEqual(w.IconId.monitor, permissionDisplay(&f).icon);
    try t.expect(work.compose.perm_rect.w > Toolbar.height);
    work.machines.host.?.control = false;
    tester.width = 360;
    try tester.advance(16);
    try t.expectEqualStrings("Read only", permissionDisplay(&f).label);
    try t.expectEqual(w.IconId.lock, permissionDisplay(&f).icon);
    const r = work.compose.perm_rect;
    const x = r.x + r.w / 2;
    const y = r.y + r.h / 2;
    try tester.moveMouse(x, y);
    try tester.advance(16);
    try tester.advance(400);
    try t.expectEqual(b.id("composer.perm"), tester.ctx.hovered.?);
    try tester.click(x, y);
    try tester.advance(16);
    try t.expect(!work.compose.perm_open);
    try t.expectEqual(0, f.actions.items.len);
}

test "composer toolbar keeps complete menu targets and centered icons at narrow widths" {
    const t = std.testing;
    for ([_]f32{ 0, Toolbar.height }) |tier| {
        for ([_]f32{ 0, 124 }) |workspace| {
            for ([_]f32{ 0, 72, 116 }) |option| {
                // Width left after padding, context, stop and send.
                for ([_]f32{ 310, 350, 420, 590, 850 }) |available| {
                    const sizes = Toolbar.fit(available, tier, Toolbar.height, workspace, 236, option);
                    var total = Toolbar.height + Toolbar.tool_gap + sizes.perm + Toolbar.gap + sizes.model;
                    if (tier != 0) total += sizes.tier + Toolbar.tool_gap;
                    if (workspace != 0) total += Toolbar.workspace_div_space + sizes.workspace;
                    if (option != 0) total += sizes.option + 1;
                    try t.expect(total <= available + 0.001);
                    for ([_]f32{ sizes.tier, sizes.perm, sizes.workspace, sizes.model, sizes.option }) |width| {
                        if (width == 0) continue;
                        try t.expect(width >= Toolbar.height);
                        const area = Toolbar.button(12, 24, width);
                        const icon = Toolbar.centered(area, Toolbar.icon_size);
                        try t.expectEqual(30, area.h);
                        try t.expectEqual(area.h / 2, Toolbar.radius);
                        try t.expectEqual(icon.y - area.y, area.bottom() - icon.bottom());
                    }
                    try t.expectEqual(tier > 0, sizes.tier > 0);
                    try t.expectEqual(workspace > 0, sizes.workspace > 0);
                    try t.expectEqual(option > 0, sizes.option > 0);
                    if (available == 850) {
                        try t.expectEqual(tier, sizes.tier);
                        try t.expectEqual(Toolbar.height, sizes.perm);
                        try t.expectEqual(workspace, sizes.workspace);
                        try t.expectEqual(option, sizes.option);
                    }
                }
            }
        }
    }
}

fn paintUnifiedCapsule(
    f: *b.Frame,
    capsule: b.R,
    left_w: f32,
    right_w: f32,
    selected: b.Model,
    current: ?models.Row,
    model_label: []const u8,
    has_effort: bool,
    has_orch: bool,
    effort_level: []const u8,
    effort_label: []const u8,
    orch_label: []const u8,
) !struct { model_clicked: bool, effort_clicked: bool, orch_clicked: bool } {
    const c = f.c;
    const s = &f.s.compose;
    const p = c.palette;
    const has_right = has_effort or has_orch;
    const persistent = has_effort and b.same(effort_level, "persistent");
    const r_left = rect(capsule.x, capsule.y, left_w, capsule.h);
    const r_right = if (has_right) rect(r_left.right() + 1, capsule.y, right_w, capsule.h) else b.R{};
    s.model_rect = r_left;
    s.effort_rect = if (has_effort) r_right else .{};
    s.orch_rect = if (has_orch) r_right else .{};

    // Hit controls registered before painting capsule interior.
    const left_hit = try c.control(b.id("model.open"), r_left, f.s.machines.host == null);
    const right_hit: w.Interaction = if (has_effort)
        try c.control(b.id("composer.effort"), r_right, f.s.machines.host == null)
    else if (has_orch)
        try c.control(b.id("composer.orch"), r_right, true)
    else
        .{};

    const group = try w.ButtonPress.begin(c, b.id("composer.capsule"), .{
        .hovered = left_hit.hovered or right_hit.hovered,
        .pressed = left_hit.pressed or right_hit.pressed,
        .clicked = left_hit.clicked or right_hit.clicked,
    });
    defer group.apply(c, capsule);
    group.trackPointer(c, capsule);
    // 1. Unified whisper-soft translucent capsule shell matching titlebar pills.
    const q = c.pixels(capsule);
    const rad = Toolbar.radius * c.scale;
    const capsule_open = s.picker_open or s.effort_open or s.orch_open;
    const capsule_ink = b.ui.glass.buttonInk(p, .subtle, false);
    try b.ui.glass.paintSoftCapsule(
        c,
        capsule,
        left_hit.hovered or right_hit.hovered,
        left_hit.pressed or right_hit.pressed,
        false,
        false,
        capsule_open,
        group.hover,
        group.lean(c, capsule),
        std.math.clamp(group.amount, 0, 1),
        group.light,
    );

    // Subtle zone hover highlight clipped inside the capsule pill.
    const hover_wash = p.surface_hover;
    // A second white wash on the active dark capsule obscures the colored level label.
    const colored_level = persistent or (has_effort and right_w != Toolbar.height and current != null);
    const option_wash = if (p.dark and colored_level) b.ui.theme.rgba(0, 0, 0, 0.50) else hover_wash;
    const left_wash = try c.tweenInteractive(b.id("composer.model.wash"), if (left_hit.hovered or s.picker_open) 1 else 0, 0.12, .easeOutCubic);
    const right_wash = try c.tweenInteractive(b.id("composer.option.wash"), if (has_right and (right_hit.hovered or s.effort_open or s.orch_open)) 1 else 0, 0.12, .easeOutCubic);
    if (left_wash > 0.001 or right_wash > 0.001) {
        try c.scene.pushClip(q, rad);
        if (left_wash > 0.001) try c.box(r_left, 0, b.ui.theme.fade(hover_wash, left_wash));
        if (has_right and right_wash > 0.001) try c.box(r_right, 0, b.ui.theme.fade(option_wash, right_wash));
        try c.scene.popClip();
    }

    const expired = models.selectionAccountExpired(f, selected);
    if (expired) {
        const rim = b.ui.theme.withAlpha(p.danger, if (p.dark) 0.72 else 0.65);
        try c.border(capsule, Toolbar.radius, b.ui.theme.withAlpha(p.danger, if (p.dark) 0.10 else 0.06), rim, 1);
    }
    if ((left_hit.focused or right_hit.focused) and c.focus_visible) {
        try c.border(if (left_hit.focused) r_left else r_right, Toolbar.radius, @splat(0), capsule_ink, b.ui.theme.focusRingWidth());
    }

    // 2. Left zone: 18x18 circular icon badge + 13.5px brand logo + 11.5px medium model name + rotating 10px chevron.
    const compact_left = r_left.w < 54;
    const left_pad_l: f32 = 6;
    const left_badge_s: f32 = 18;
    const left_gap_l: f32 = 5;
    const left_gap_r: f32 = 4;
    const left_chev_s: f32 = 10;
    const left_pad_r: f32 = 7;
    const left_avail_tw = @max(0, r_left.w - (left_pad_l + left_badge_s + left_gap_l + left_gap_r + left_chev_s + left_pad_r));
    const left_tw = if (compact_left) 0 else @min(left_avail_tw, try b.textWidth(c, model_label, 11.5, .medium));
    const left_start_x = if (compact_left) r_left.x else r_left.x + left_pad_l + @max(0, (left_avail_tw - left_tw) * 0.5);
    {
        const badge = if (compact_left) Toolbar.centered(r_left, left_badge_s) else Toolbar.glyph(r_left, left_start_x, left_badge_s);
        const badge_bg = if (expired)
            p.danger_surface
        else if (p.dark)
            b.ui.theme.rgba(255, 255, 255, 0.08)
        else
            b.ui.theme.rgba(255, 255, 255, 0.78);
        const badge_rim = if (expired)
            b.ui.theme.withAlpha(p.danger, 0.45)
        else if (p.dark)
            b.ui.theme.rgba(255, 255, 255, 0.14)
        else
            b.ui.theme.rgba(22, 26, 34, 0.10);
        try c.border(badge, 9, badge_bg, badge_rim, 1);
        const mark = rect(badge.x + 2.25, badge.y + 2.25, 13.5, 13.5);
        if (expired) {
            try c.icon(.alert_triangle, rect(badge.x + 3.5, badge.y + 3.5, 11, 11), p.danger);
        } else if (selected.model.len == 0) {
            try c.runtimeBrand(selected.runtime, mark, null);
        } else if (current) |row| {
            try c.brandSlug(row.brandSlug(), mark, null);
        } else try c.modelBrand(selected.runtime, selected.model, mark, null);
    }
    if (left_hit.hovered) {
        if (expired) {
            try tooltipDelayed(c, r_left, f.s.tr("Account session expired — sign in again or switch model", "账号登录已失效，请重新登录或切换模型"), 0.25);
        } else if (compact_left) {
            try tooltipDelayed(c, r_left, model_label, 0.5);
        }
    }
    if (!compact_left) {
        const text_x = left_start_x + left_badge_s + left_gap_l;
        const chev_x = text_x + left_tw + left_gap_r;
        try c.labelWeight(rect(text_x, r_left.y, @min(left_avail_tw + 1, left_tw + 1), r_left.h), model_label, 11.5, .medium, if (expired) p.danger else capsule_ink, false);
        const model_chev = try c.tweenInteractive(b.id("composer.model.chev"), if (s.picker_open) 1 else 0, 0.16, .easeOut);
        try b.live_shimmer.paintDownChevron(c, Toolbar.glyph(r_left, chev_x, left_chev_s), model_chev, if (expired) p.danger else toolbarInk(p));
    }

    // 3. Center 1x14 vertical hairline + Right zone (Effort gauge / ∞ icon + label, or AGY Orchestrator).
    if (has_right) {
        try c.divider(rect(r_left.right(), capsule.y + (capsule.h - 14) / 2, 1, 14));

        if (right_w == Toolbar.height) {
            if (persistent) {
                try c.icon(.infinity, Toolbar.centered(r_right, 16), b.ui.effort_slider.persistentInk(p));
            } else {
                try c.runtimeBrand(selected.runtime, Toolbar.centered(r_right, Toolbar.icon_size), null);
            }
            if (right_hit.hovered) try tooltipDelayed(c, r_right, if (has_effort) effort_label else orch_label, 0.35);
            return .{ .model_clicked = left_hit.clicked, .effort_clicked = has_effort and right_hit.clicked, .orch_clicked = has_orch and right_hit.clicked };
        }
        const right_pad_l: f32 = 8;
        const right_pad_r: f32 = 10;
        const brand_s: f32 = 12;
        const right_text = if (has_effort) effort_label else orch_label;
        const inner_w = @max(0, r_right.w - right_pad_l - right_pad_r);

        if (persistent) {
            const inf_s: f32 = 16;
            const gap: f32 = 4;
            const fixed_w = brand_s + gap + inf_s + gap;
            const avail_tw = @max(0, inner_w - fixed_w);
            const tw = @min(avail_tw, try b.textWidth(c, effort_label, 11, .medium));
            var zx = r_right.x + right_pad_l + @max(0, (avail_tw - tw) * 0.5);
            const ink = b.ui.effort_slider.persistentInk(p);
            try c.runtimeBrand(selected.runtime, Toolbar.glyph(r_right, zx, brand_s), null);
            zx += brand_s + gap;
            try c.icon(.infinity, Toolbar.glyph(r_right, zx, inf_s), ink);
            zx += inf_s + gap;
            try c.labelWeight(rect(zx, r_right.y, @min(avail_tw + 1, tw + 1), r_right.h), effort_label, 11, .medium, ink, false);
        } else if (has_effort and current != null) {
            const gauge_w: f32 = 14;
            const gap: f32 = 5;
            const fixed_w = brand_s + gap + gauge_w + gap;
            const avail_tw = @max(0, inner_w - fixed_w);
            const tw = @min(avail_tw, try b.textWidth(c, effort_label, 11, .medium));
            var zx = r_right.x + right_pad_l + @max(0, (avail_tw - tw) * 0.5);
            try c.runtimeBrand(selected.runtime, Toolbar.glyph(r_right, zx, brand_s), null);
            zx += brand_s + gap;
            const gauge = try effortGaugeRatio(f, current.?, effort_level);
            const track = rect(zx, r_right.y + (r_right.h - 4.5) * 0.5, gauge_w, 4.5);
            try b.ui.effort_slider.paintFlowGauge(c, b.id("composer.effort.gauge"), track, gauge.ratio, gauge.ultra);
            zx += gauge_w + gap;
            const eff_ink = b.ui.effort_slider.flowLevelInk(p, gauge.ultra);
            try c.labelWeight(rect(zx, r_right.y, @min(avail_tw + 1, tw + 1), r_right.h), effort_label, 11, .medium, eff_ink, false);
        } else {
            const gap: f32 = 5;
            const fixed_w = brand_s + gap;
            const avail_tw = @max(0, inner_w - fixed_w);
            const tw = @min(avail_tw, try b.textWidth(c, right_text, 11, .medium));
            var zx = r_right.x + right_pad_l + @max(0, (avail_tw - tw) * 0.5);
            try c.runtimeBrand(selected.runtime, Toolbar.glyph(r_right, zx, brand_s), null);
            zx += brand_s + gap;
            try c.labelWeight(rect(zx, r_right.y, @min(avail_tw + 1, tw + 1), r_right.h), right_text, 11, .medium, capsule_ink, false);
        }
    }

    return .{
        .model_clicked = left_hit.clicked,
        .effort_clicked = has_effort and right_hit.clicked,
        .orch_clicked = has_orch and right_hit.clicked,
    };
}

fn workspaceState(f: *b.Frame, state: []const u8) []const u8 {
    if (b.same(state, "snapshot")) return f.s.tr("Snapshot", "快照");
    if (b.same(state, "active")) return f.s.tr("Active", "使用中");
    if (b.same(state, "retained")) return f.s.tr("Directory retained", "已保留目录");
    if (b.same(state, "suspended")) return f.s.tr("Suspended", "已挂起");
    return f.s.tr("Unavailable", "暂时不可用");
}

fn validationState(f: *b.Frame, state: []const u8) []const u8 {
    if (b.same(state, "passed")) return f.s.tr("passed", "通过");
    if (b.same(state, "failed")) return f.s.tr("failed", "失败");
    if (b.same(state, "stale")) return f.s.tr("stale", "已过期");
    if (b.same(state, "running")) return f.s.tr("running", "验证中");
    return f.s.tr("pending", "待验证");
}

fn previewSubtitle(f: *b.Frame) ![]const u8 {
    const status = f.s.workspace_status;
    const none = f.s.tr("Inspect changes without writing to the target", "仅预览变更，保留目标原样");
    const prev = status.latest_preview orelse return none;
    if (!b.same(status.workspace_token, f.thread.WorkspaceToken) or !b.same(prev.source_id, f.thread.WorkspaceID)) return none;
    if (prev.applied) return f.s.tr("Previous merge applied", "上次合并已写回");
    if (prev.stale or prev.revision != f.thread.WorkspaceRevision)
        return f.s.tr("Workspace changed. Preview again.", "工作区已变化，请重新预览");
    if (prev.validation_blocked and !b.same(prev.source_validation, "failed") and !b.same(prev.candidate_validation, "failed"))
        return f.s.tr("A previous check still blocks this merge", "仍有未通过的验证，暂不能合并");
    return std.fmt.allocPrint(f.c.temp(), "{s} {s} · {s} · {s} {s}", .{
        f.s.tr("Last source", "上次源验证"),
        validationState(f, prev.source_validation),
        if (prev.clean) f.s.tr("clean", "无冲突") else f.s.tr("conflicts", "有冲突"),
        f.s.tr("result", "结果"),
        validationState(f, prev.candidate_validation),
    });
}

fn agenticEnabled(f: *const b.Frame) bool {
    const settings = f.store.settings orelse return false;
    const control = settings.value.agenticfs orelse return false;
    return control.enabled;
}

fn workspaceSession(f: *const b.Frame) bool {
    return f.s.machines.host == null and f.thread.ID.len > 0 and
        (agenticEnabled(f) or f.thread.WorkspaceToken.len > 0);
}

fn showWorkspaceStrip(f: *const b.Frame) bool {
    return isNewSessionCanvas(f) or workspaceSession(f);
}

fn workspaceButtonInfo(f: *b.Frame) struct {
    icon: w.IconId,
    label: []const u8,
    remote: bool,
    is_afs: bool,
} {
    const active_mode = activeWorkspaceMode(f);
    const remote = f.s.machines.host != null;
    const is_afs = !remote and (b.same(active_mode, "agenticfs") or (b.same(active_mode, "isolated") and agenticEnabled(f)));
    const is_wt = !remote and (b.same(active_mode, "worktree") or b.same(active_mode, "isolated") or is_afs);
    const label = if (f.s.machines.host) |host|
        b.fallback(host.name, host.device_id)
    else if (is_afs)
        b.fallback(f.thread.WorkspaceName, "AgenticFS")
    else if (is_wt)
        f.s.tr("Isolated worktree", "独立工作树")
    else
        f.s.tr("Current checkout", "当前工作副本");
    const icon: w.IconId = if (remote) .monitor else if (is_afs) .layers else if (is_wt) .git_fork else .folder;
    return .{ .icon = icon, .label = label, .remote = remote, .is_afs = is_afs };
}

fn workspaceTooltip(f: *b.Frame, label: []const u8, is_afs: bool, compact: bool) !?[]const u8 {
    if (is_afs and f.thread.WorkspaceState.len > 0) {
        const state = workspaceState(f, f.thread.WorkspaceState);
        const status = f.s.workspace_status;
        if (status.workspace_token.len > 0 and b.same(status.workspace_token, f.thread.WorkspaceToken)) {
            return try std.fmt.allocPrint(f.c.temp(), "{s} · {s} · {s} {d} MiB", .{
                label,
                state,
                f.s.tr("idle cache", "可回收缓存"),
                status.cache.idle_bytes >> 20,
            });
        }
        return try std.fmt.allocPrint(f.c.temp(), "{s} · {s}", .{ label, state });
    }
    return if (compact) label else null;
}

fn activeWorkspaceMode(f: *const b.Frame) []const u8 {
    if (f.thread.ID.len == 0) return f.s.workspace_mode;
    if (f.thread.WorkspaceMode.len > 0) return f.thread.WorkspaceMode;
    return if (f.thread.Worktree.len > 0 and !b.app.store.sameWorkspacePath(f.thread.Worktree, f.project.Path)) "worktree" else "local";
}

fn workspaceMenu(f: *b.Frame) !void {
    const c = f.c;
    const s = &f.s.compose;
    const arena = c.temp();
    const active = activeWorkspaceMode(f);
    const managed = b.same(active, "agenticfs");
    const enabled = agenticEnabled(f);
    const session = workspaceSession(f);
    const status = f.s.workspace_status;
    const entries = status.workspaces orelse &.{};
    var items: [11]RichMenuItem = undefined;
    var actions: [items.len]?b.WorkbenchAction = @splat(null);
    var count: usize = 2;
    var selected: usize = if (managed) items.len else if (b.same(active, "worktree") or b.same(active, "isolated")) 1 else 0;
    items[0] = .{
        .icon = .folder,
        .title = f.s.tr("Current checkout", "项目主目录"),
        .subtitle = f.s.tr("Work directly in this project folder", "直接在当前项目目录中编辑文件"),
    };
    actions[0] = if (session) .{ .workspace_action = .{ .kind = .select, .id = "local" } } else .{ .set_workspace_mode = "local" };
    items[1] = .{
        .icon = .git_fork,
        .title = if (session) f.s.tr("New Git worktree", "新建 Git 工作树") else f.s.tr("Isolated worktree", "独立工作树"),
        .subtitle = f.s.tr("Run in an isolated Git worktree branch", "在独立的 Git 工作树分支中执行"),
    };
    actions[1] = if (session) .{ .workspace_action = .{ .kind = .worktree } } else .{ .set_workspace_mode = "worktree" };
    if (enabled) {
        if (!session and b.same(active, "isolated")) selected = count;
        items[count] = .{
            .icon = .layers,
            .title = if (session) f.s.tr("New AgenticFS workspace", "新建 AgenticFS 工作区") else "AgenticFS",
            .subtitle = f.s.tr("Fork a snapshot and check out on demand", "从快照分叉，按需生成工作目录"),
        };
        actions[count] = if (session) .{ .workspace_action = .{ .kind = .create } } else .{ .set_workspace_mode = "isolated" };
        count += 1;
    }
    if (session and managed) {
        var child = false;
        var target = f.s.tr("Project folder", "项目主目录");
        for (entries) |entry| {
            if (!b.same(entry.id, f.thread.WorkspaceID) or entry.parent_id.len == 0) continue;
            child = true;
            target = entry.parent_id;
            for (entries) |parent| if (b.same(parent.id, entry.parent_id)) {
                target = parent.name;
                break;
            };
        }
        const latest_main = child and status.latest_preview != null and b.same(status.latest_preview.?.destination, "main");
        const validation = if (latest_main) f.s.tr("Preview changes to the parent workspace", "预览合回父工作区的改动") else try previewSubtitle(f);
        items[count] = .{ .icon = .git_branch, .title = try std.fmt.allocPrint(arena, "{s} → {s}", .{ f.s.tr("Preview merge", "预览合并"), target }), .subtitle = validation };
        actions[count] = .{ .workspace_action = .{ .kind = .preview } };
        count += 1;
        if (child) {
            items[count] = .{
                .icon = .folder,
                .title = f.s.tr("Preview merge → Project folder", "预览合并 → 项目主目录"),
                .subtitle = if (latest_main) try previewSubtitle(f) else f.s.tr("Only changes made in this child workspace", "仅包含当前子工作区的改动"),
            };
            actions[count] = .{ .workspace_action = .{ .kind = .preview_main } };
            count += 1;
        }
        if (f.thread.Worktree.len == 0) {
            items[count] = .{ .icon = .folder, .title = f.s.tr("Prepare working directory", "生成工作目录"), .subtitle = workspaceState(f, f.thread.WorkspaceState) };
            actions[count] = .{ .workspace_action = .{ .kind = .activate } };
            count += 1;
        }
    }
    const page_size = 4;
    if (session and entries.len > 0) {
        const pages = (entries.len + page_size - 1) / page_size;
        s.worktree_page = @min(s.worktree_page, pages - 1);
        const start = s.worktree_page * page_size;
        for (entries[start..@min(start + page_size, entries.len)]) |entry| {
            const current = b.same(entry.id, f.thread.WorkspaceID);
            if (current) selected = count;
            items[count] = .{
                .icon = .layers,
                .title = entry.name,
                .subtitle = try std.fmt.allocPrint(arena, "{s} · {s} · {s}", .{
                    workspaceState(f, entry.state), entry.id[0..@min(entry.id.len, 8)],
                    if (current) f.s.tr("Selected", "当前工作区") else f.s.tr("Switch", "切换"),
                }),
            };
            actions[count] = .{ .workspace_action = .{ .kind = .select, .id = entry.id } };
            count += 1;
        }
        if (pages > 1) {
            items[count] = .{ .icon = .layers, .title = f.s.tr("More workspaces", "更多工作区"), .subtitle = try std.fmt.allocPrint(arena, "{d} / {d}", .{ s.worktree_page + 1, pages }) };
            count += 1;
        }
    }
    if (try paintRichMenu(c, b.id("composer.worktree.menu"), s.worktree_rect, if (session) 340 else 276, items[0..count], selected, &s.worktree_open)) |chosen| {
        if (actions[chosen]) |action| {
            if (action == .set_workspace_mode) f.s.workspace_mode = action.set_workspace_mode;
            try f.emit(action);
        } else {
            s.worktree_page = (s.worktree_page + 1) % ((entries.len + page_size - 1) / page_size);
            s.worktree_open = true;
        }
        c.requestFrame();
    }
}

fn paintInlineWorkspaceControl(f: *b.Frame, x: f32, toolbar_y: f32, width: f32, ink: w.Color) !void {
    const c = f.c;
    const s = &f.s.compose;
    const p = c.palette;
    const info = workspaceButtonInfo(f);
    const ws_r = Toolbar.button(x, toolbar_y, width);
    s.worktree_rect = ws_r;

    const wt_hit = try c.control(b.id("composer.worktree"), ws_r, !info.remote);
    const wt_press = try w.ButtonPress.begin(c, b.id("composer.worktree"), .{
        .hovered = wt_hit.hovered or s.worktree_open,
        .pressed = wt_hit.pressed,
        .clicked = wt_hit.clicked,
    });
    if (!info.remote) try Toolbar.surface(c, ws_r, wt_hit, wt_press);
    const wt_ink = if (wt_hit.hovered or s.worktree_open) b.ui.glass.buttonInk(p, .subtle, false) else ink;
    const compact = ws_r.w <= Toolbar.height + 0.5;
    if (compact) {
        try c.icon(info.icon, Toolbar.centered(ws_r, Toolbar.icon_size), wt_ink);
    } else if (info.remote) {
        const pad_x: f32 = 10;
        const inner = ws_r.inset(.symmetric(@min(pad_x, ws_r.w * 0.25), 0));
        const icon_s: f32 = 14;
        const gap_l: f32 = 5;
        const avail_tw = @max(0, inner.w - icon_s - gap_l);
        const tw = @min(avail_tw, try b.textWidth(c, info.label, 12, .medium));
        const start_x = inner.x + @max(0, (inner.w - (icon_s + gap_l + tw)) * 0.5);
        try c.icon(info.icon, Toolbar.glyph(ws_r, start_x, icon_s), wt_ink);
        try c.labelWeight(rect(start_x + icon_s + gap_l, ws_r.y, @min(avail_tw, tw + 1), ws_r.h), info.label, 12, .medium, wt_ink, false);
    } else {
        const pad_x: f32 = 10;
        const inner = ws_r.inset(.symmetric(@min(pad_x, ws_r.w * 0.25), 0));
        const icon_s: f32 = 14;
        const gap_l: f32 = 5;
        const gap_r: f32 = 4;
        const chev_w: f32 = 10;
        const avail_tw = @max(0, inner.w - icon_s - gap_l - gap_r - chev_w);
        const tw = @min(avail_tw, try b.textWidth(c, info.label, 12, .medium));
        const content_w = icon_s + gap_l + tw + gap_r + chev_w;
        const start_x = inner.x + @max(0, (inner.w - content_w) * 0.5);
        try c.icon(info.icon, Toolbar.glyph(ws_r, start_x, icon_s), wt_ink);
        try c.labelWeight(rect(start_x + icon_s + gap_l, ws_r.y, @min(avail_tw, tw + 1), ws_r.h), info.label, 12, .medium, wt_ink, false);
        const wt_chev = try c.tweenInteractive(b.id("composer.worktree.chev"), if (s.worktree_open) 1 else 0, 0.16, .easeOut);
        try b.live_shimmer.paintDownChevron(c, Toolbar.glyph(ws_r, start_x + icon_s + gap_l + tw + gap_r, chev_w), wt_chev, wt_ink);
    }
    wt_press.apply(c, ws_r);
    if (wt_hit.hovered and !s.worktree_open) {
        if (try workspaceTooltip(f, info.label, info.is_afs, compact)) |tip| {
            try tooltipDelayed(c, ws_r, tip, 0.45);
        }
    }
    if (wt_hit.clicked) {
        const next_open = !s.worktree_open;
        closeAllMenus(s);
        s.worktree_open = next_open;
        if (next_open and workspaceSession(f)) {
            s.worktree_page = 0;
            try f.emit(.{ .workspace_action = .{ .kind = .status } });
        }
    }
}

fn botComposer(f: *b.Frame, dock: b.R) !void {
    const c = f.c;
    const state = &f.s.compose;
    const editor = &state.draft().editor;
    const bot = f.s.bots.current().?;
    const metrics = w.measureEditor(c, editor, .{ .font = .{ .px = f.s.chat_font_size } }, dock.w - 104);
    const h = @max(50, @ceil(metrics.height(1, state.editor_max_lines)) + 30);
    const r = rect(dock.x, dock.bottom() - h, dock.w, h);
    const focused = c.layout.focused == b.id("composer.editor");
    try c.region(b.id("composer.dock"), r, false, .default);
    try b.ui.glass.paintFloatingSurface(c, r, 25, focused, .composer);
    state.editor_rect = rect(r.x + 44, r.y + 7, r.w - 88, r.h - 14);
    try textArea(f, state.editor_rect, dock.bottom() - 42);
    const ready = std.mem.trim(u8, editor.text(), " \n\r\t").len > 0;
    const plus = Toolbar.button(r.x + 10, r.bottom() - 10 - Toolbar.height, Toolbar.height);
    if ((try w.iconButton(c, b.id("bot.assign"), plus, .plus, .{
        .pill = true,
        .tooltip = f.s.tr("Delegate a task", "派发任务"),
        .disabled = bot.invalidated or f.s.bots.pending or f.run != null,
    })).clicked) try f.emit(.{ .bot_panel = .dispatch });
    const stop = f.run != null and !ready;
    const send = Toolbar.button(r.right() - 10 - Toolbar.height, plus.y, Toolbar.height);
    const cancelling = stop and b.same(f.run.?.State, "cancelling");
    const enabled = !f.s.bots.pending and (ready or stop) and !cancelling;
    const hit = try c.control(b.id("send"), send, enabled);
    const press = try w.ButtonPress.begin(c, b.id("send"), hit);
    if (enabled) press.trackPointer(c, send);
    if (stop) {
        try b.ui.glass.paintLiquidButtonEx(c, send, Toolbar.radius, .stop, hit.hovered, hit.pressed, hit.focused, !enabled, press.hover, press.lean(c, send), std.math.clamp(press.amount, 0, 1), press.light);
        const stop_ink = b.ui.glass.buttonInk(c.palette, .stop, !enabled and !cancelling);
        if (cancelling) {
            try b.live_shimmer.paintSpinningLoader(f, Toolbar.centered(send, 14), stop_ink, f.store.connected);
        } else {
            try c.box(Toolbar.centered(send, Toolbar.stop_size), 2, stop_ink);
        }
    } else {
        const arrow_ink = try b.ui.glass.paintPrimaryTransition(c, send, hit, if (enabled) 1 else 0, press);
        try c.icon(.arrow_up, Toolbar.centered(send, Toolbar.icon_size), arrow_ink);
    }
    press.apply(c, send);
    if (hit.clicked) {
        if (stop) try f.emit(.{ .cancel_run = .{ .RunID = f.run.?.ID } }) else try submitMode(f, false);
    }
    if (hit.hovered) try tooltipDelayed(c, send, if (stop) f.s.tr("Stop", "停止") else f.s.tr("Send", "发送"), 0.35);
}

pub fn paint(f: *b.Frame, dock: b.R) !void {
    if (f.s.bot_active) return botComposer(f, dock);
    const c = f.c;
    const s = &f.s.compose;
    const d = s.draft();
    const p = c.palette;
    const show_workspace = showWorkspaceStrip(f);
    const r = dock;

    const side_pad = dockSidePadding(r.w);
    const focused = c.layout.focused == b.id("composer.editor");
    const marquee_active = focused and !f.s.dragging_files;

    try c.region(b.id("composer.dock"), dock, false, .default);

    // Subtle colored elevation glow behind focused composer card (MyGo v0.2.0).
    if (s.marquee.focus_alpha > 0.01 and !f.s.dragging_files) {
        const q = c.pixels(dock);
        const glow_col = switch (p.preset) {
            .spring_missive => if (p.dark)
                b.ui.theme.withAlpha(p.accent_fill, 0.12 * s.marquee.focus_alpha)
            else
                b.ui.theme.withAlpha(b.ui.theme.hex(0x3BB4A5), 0.10 * s.marquee.focus_alpha),
            .nebula => b.ui.theme.withAlpha(p.primary_fill, (if (p.dark) @as(f32, 0.22) else 0.18) * s.marquee.focus_alpha),
            .graphite => b.ui.theme.withAlpha(p.shadow, 0.12 * s.marquee.focus_alpha),
            .velvet_eclipse, .glacier_violet, .wonder_horizon, .aurora_slate => b.ui.theme.withAlpha(p.primary_fill, (if (p.dark) @as(f32, 0.20) else 0.15) * s.marquee.focus_alpha),
        };
        try c.scene.shadow(.{ q[0], q[1] + 10 * c.scale, q[2], q[3] }, 14 * c.scale, glow_col, 15 * c.scale, q, false);
    }

    try b.ui.glass.paintFloatingSurface(c, dock, 14, focused, .composer);
    try marquee.paint(f, dock, 14, &s.marquee, marquee_active, false);

    var top = r.y + 13;

    // 0. Cross-agent context handoff / native resume notice on existing sessions
    if (crossAgentNotice(f)) |notice| {
        try paintCrossAgentBanner(f, rect(r.x + side_pad, top, r.w - side_pad * 2, 23), notice);
        top += 28;
    }

    // 1. Composer annotation strip (when user quoted/annotated messages)
    const ann_h = b.chat_annotations.stripHeight(&f.s.timeline.annotations);
    if (ann_h > 0) {
        try b.chat_annotations.paintComposerStrip(f, rect(r.x + side_pad, top, r.w - side_pad * 2, ann_h));
        top += ann_h;
    }

    // 2. Structured @agent / /skill removable visual chips
    if (d.delegations.items.len > 0 or d.skills.items.len > 0) {
        try paintStructuredChips(f, rect(r.x + side_pad, top, r.w - side_pad * 2, 26));
        top += 28;
    }

    // 3. Attachment strip height & opacity animations (0 <-> 62px, 180ms softEase + send launch lift).
    const has_files = d.files.items.len > 0;
    if (has_files) d.clearExitingAttachments();
    const target_att_h = attachmentTargetHeight(f, d.files.items, r.w);
    const dur_h: f64 = if (has_files) 0.18 else if (d.att_from_send) 0.155 else 0.165;
    const ease_h: b.core.motion.Easing = if (!has_files and d.att_from_send) .exitEase else .softEase;
    const att_h = try c.tween(b.id("composer.att.h"), target_att_h, dur_h, ease_h);
    const dur_op: f64 = if (has_files) 0.135 else if (d.att_from_send) 0.065 else 0.10;
    const ease_op: b.core.motion.Easing = if (!has_files and d.att_from_send) .exitEase else .easeOut;
    const att_op = try c.tween(b.id("composer.att.op"), if (has_files) 1 else 0, dur_op, ease_op);
    s.att_visual_h = att_h;
    d.att_had_items = has_files;

    const att_top = top;
    const toolbar_y = r.bottom() - 12 - Toolbar.height;
    const editor_top = att_top + att_h;
    s.editor_rect = rect(r.x + side_pad, editor_top, r.w - side_pad * 2, @max(22, toolbar_y - 8 - editor_top));
    // Render editor before live attachments so newly-added attachment hit targets remain clickable on frame 0
    // while the attachment strip glides smoothly from 0 -> 62px.
    try textArea(f, s.editor_rect, toolbar_y);

    if (has_files) {
        var removal: ?usize = null;
        const first_item = c.scene.items.items.len;
        const first_clip = c.scene.clips.items.len;
        const clip_h = @max(0, att_h);
        if (clip_h < target_att_h - 0.5) try c.scene.pushClip(c.pixels(rect(r.x + side_pad - 2, att_top - 4, r.w - side_pad * 2 + 4, clip_h + 4)), 0);
        var flow = attachmentLayout(r, att_top);
        for (d.files.items, 0..) |file, i| {
            const chip = flow.next(f, file);
            const key = w.childId(b.id("attachment"), i);
            if (b.image_lightbox.hasPreview(f, file)) {
                try b.image_lightbox.attachmentThumbnail(f, key, chip, file);
                const close = rect(chip.right() - 15, chip.y - 2, 17, 17);
                const hit = try c.control(b.keyId(key, "remove"), close, true);
                try c.border(close, 8.5, p.panel_opaque, p.border_subtle, 1);
                try c.icon(.x, close.inset(.all(3)), if (hit.hovered) p.danger else p.text);
                if (hit.clicked) removal = i;
            } else if ((try w.button(c, key, chip, .{ .label = b.fallback(file.name, file.path), .mark = .{ .file = b.fallback(file.path, file.name) }, .trailing = .x, .variant = .accent_pill })).clicked) removal = i;
        }
        if (clip_h < target_att_h - 0.5) try c.scene.popClip();
        if (att_op < 0.999) {
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, 0, 1, 1, 0, 0, att_op);
        }
        if (removal) |i| {
            if (d.files.items.len == 1) try d.stashExitingAttachments(d.files.items, false);
            _ = d.files.orderedRemove(i);
            if (d.files.items.len == 0) {
                d.files = .empty;
                _ = d.storage.reset(.free_all);
            }
            c.requestFrame();
        }
    } else if (d.exiting_files.items.len > 0) {
        if (att_h > 0.5 and att_op > 0.01) {
            const first_item = c.scene.items.items.len;
            const first_clip = c.scene.clips.items.len;
            const clip_r = rect(r.x + side_pad - 2, att_top - 14, r.w - side_pad * 2 + 4, att_h + 14);
            try c.scene.pushClip(c.pixels(clip_r), 0);
            var flow = attachmentLayout(r, att_top);
            for (d.exiting_files.items) |file| {
                const preview = b.image_lightbox.hasPreview(f, file);
                const chip = flow.next(f, file);
                try c.border(chip, if (preview) 10 else 12, p.surface_raised, p.border_subtle, 1);
                if (!preview) {
                    try c.fileIcon(b.fallback(file.path, file.name), rect(chip.x + 8, chip.y + (chip.h - 14) / 2, 14, 14));
                    try c.labelWeight(rect(chip.x + 26, chip.y, @max(0, chip.w - 34), chip.h), b.fallback(file.name, file.path), 12, .medium, p.text, false);
                }
            }
            try c.scene.popClip();
            const lift_y = if (d.att_from_send) -(1 - att_op) * 12 * c.scale else 0;
            const sc = if (d.att_from_send) 0.96 + 0.04 * att_op else 0.98 + 0.02 * att_op;
            const pivot_x = (r.x + r.w * 0.5) * c.scale;
            const pivot_y = (att_top + att_h * 0.5) * c.scale;
            c.scene.applyPoseAndOpacity(first_item, first_clip, 0, lift_y, sc, sc, pivot_x, pivot_y, att_op);
        } else {
            d.clearExitingAttachments();
        }
    }

    if (c.events.items.len != 0 and bounds(f, f.s.content_rect).h != dock.h) c.requestFrame();

    // 4. Single-row bottom toolbar
    //    LEFT:  [Attach] [Speed] [Perm]  (| [Workspace selector])
    //    RIGHT: [Context pill] [Unified Model | Effort capsule] [Stop?] [Send circle]
    const selected = selection(f);
    const picker_id = b.id("model.pop");
    const full_catalog = s.picker_open or w.popoverMounted(c, picker_id) or s.effort_open;
    const catalog = try models.Catalog.init(f, selected, full_catalog);
    const current = catalog.find(selected);
    const model_label = if (f.s.machines.new_project.len != 0) f.s.tr("Project default", "项目默认") else if (current) |row| row.label else if (f.s.machines.host != null and f.thread.Model.len > 0) f.thread.Model else models.runtimeName(selected.runtime);
    const effort_level = if (f.s.machines.host != null) f.thread.Effort else if (current) |row| composerEffort(f, row) else "";
    if (f.thread.ID.len == 0) s.recordResolved(selected, effort_level);
    const effort_label = models.effortLabel(f.s, effort_level);
    const remote_view = f.s.machines;
    const on_host = remote_view.host != null;
    const ready = if (on_host) remote_view.can_send and std.mem.trim(u8, d.editor.text(), " \t\r\n").len > 0 else std.mem.trim(u8, d.editor.text(), " \t\r\n").len > 0 or hasStructuredDraft(d) or f.s.timeline.annotations.items.items.len > 0;

    // 4a. Bottom-RIGHT actions: Send circle (30x30 r=15), Stop circle (30x30 r=15) left of Send.
    const pose = s.actions.sample(c, f.run != null and (!on_host or (remote_view.host.?.control and remote_view.ready)), ready, false);
    const slot = Toolbar.height + Toolbar.gap;
    const end = r.right() - side_pad;
    const circles = pose.circles(end, toolbar_y);
    const send_r = circles.send;
    const send_alpha = send_r.w / Toolbar.height;
    if (send_r.w >= 1) {
        const send_hit = if (send_r.w >= 20 and (f.run == null or ready)) try c.control(b.id("send"), send_r, ready) else w.Interaction{};
        const press = try w.ButtonPress.begin(c, b.id("send"), send_hit);
        const charge = std.math.clamp(pose.ready / send_alpha, 0, 1);
        if (ready) press.trackPointer(c, send_r);
        const arrow_ink = try b.ui.glass.paintPrimaryTransition(c, send_r, send_hit, charge, press);
        const arrow = Toolbar.centered(send_r, (Toolbar.icon_size - 2 * (1 - charge)) * send_alpha);
        if (send_r.w >= 8) try c.icon(.arrow_up, arrow, arrow_ink);
        press.apply(c, send_r);
        if (send_hit.hovered and ready) {
            const rt = activeRunRuntime(f);
            const tip = if (canSteer(f.run, rt))
                if (draftSteerBlock(d, rt)) |reason| reason.hint(f.s) else f.s.tr("Enter: Queue message · Alt+Enter: Steer", "Enter 排队发送 · Alt+Enter 插话")
            else if (f.run != null)
                f.s.tr("Queue message (Enter)", "排队发送 (Enter)")
            else
                f.s.tr("Send message (Enter)", "发送消息 (Enter)");
            try tooltipDelayed(c, send_r, tip, 0.35);
        }
        if (send_hit.clicked) try submitMode(f, false);
    }

    const right_x = end - slot * (1 + pose.pair);
    if (circles.stop.w >= 1) {
        const cancelling = if (f.run) |run| b.same(run.State, "cancelling") else false;
        const stop_r = circles.stop;
        const stop_hit = if (f.run != null and stop_r.w >= 20) try c.control(b.id("stop"), stop_r, !cancelling) else w.Interaction{};
        const press = try w.ButtonPress.begin(c, b.id("stop"), stop_hit);
        if (!cancelling) press.trackPointer(c, stop_r);
        try b.ui.glass.paintLiquidButtonEx(
            c,
            stop_r,
            stop_r.w * 0.5,
            .stop,
            stop_hit.hovered,
            stop_hit.pressed,
            stop_hit.focused,
            cancelling,
            press.hover,
            press.lean(c, stop_r),
            std.math.clamp(press.amount, 0, 1),
            press.light,
        );
        const stop_ink = b.ui.glass.buttonInk(p, .stop, false);
        if (cancelling and stop_r.w >= 20) {
            try b.live_shimmer.paintSpinningLoader(f, Toolbar.centered(stop_r, 14), stop_ink, f.store.connected);
        } else if (stop_r.w >= 8) {
            try c.box(Toolbar.centered(stop_r, Toolbar.stop_size * pose.stop), 2 * pose.stop, stop_ink);
        }
        press.apply(c, stop_r);
        if (stop_hit.hovered) try tooltipDelayed(c, stop_r, if (cancelling) f.s.tr("Stopping…", "正在停止…") else f.s.tr("Stop run (Esc)", "停止运行 (Esc)"), 0.35);
        if (stop_hit.clicked) if (f.run) |run| try f.emit(.{ .cancel_run = .{ .RunID = run.ID } });
    }

    // 4b. Measure both groups before allocating the remaining model and workspace widths.
    const has_tiers = !on_host and current != null and current.?.service_tiers.len > 0;
    const show_speed = has_tiers or supportsSpeedRuntime(selected.runtime);
    const cur_tier = activeServiceTier(f, current);
    const tier_index = if (has_tiers) speedIndex(current.?.service_tiers, cur_tier) else 0;
    const tier_opt = if (has_tiers) current.?.service_tiers[tier_index] else b.p.ServiceTierOption{ .tier = cur_tier };
    const tier_lbl = localizedSpeedTitle(f.s, tier_opt.tier, tier_opt.name);
    if (on_host) s.perm_open = false;
    const permission = permissionDisplay(f);
    const has_orch = !on_host and isOrchestratorAvailable(f, selected, current);
    const has_effort = if (on_host) f.thread.Effort.len != 0 else !has_orch and current != null and selected.runtime.len > 0;
    const orch_label: []const u8 = if (has_orch) blk: {
        const cfg = activeOrchestrator(f, try orchestratorRoles(f, current));
        break :blk try std.fmt.allocPrint(c.temp(), "{s}/{s}", .{ shortOrchToken(cfg.planner_model), shortOrchToken(cfg.executor_model) });
    } else "";
    const ws_want: f32 = if (show_workspace) blk: {
        const info = workspaceButtonInfo(f);
        const pad: f32 = if (info.remote) 39 else 53; // pad_x 10*2 + icon 14 + gap 5 + (gap 4 + chev 10)
        break :blk pad + try b.textWidth(c, info.label, 12, .medium);
    } else 0;

    const tel = try b.computeSessionTelemetry(f);
    const ctx_width = try b.telemetry.contextPillWidth(f, tel);
    const ctx_space = if (ctx_width > 0) ctx_width + Toolbar.gap else 0;
    const sizes = Toolbar.fit(
        right_x - r.x - side_pad - ctx_space,
        if (show_speed) Toolbar.height else 0,
        if (on_host) Toolbar.label_pad + try b.textWidth(c, permission.label, 12, .medium) else Toolbar.height,
        ws_want,
        50 + try b.textWidth(c, model_label, 11.5, .medium),
        if (has_effort) 54 + try b.textWidth(c, effort_label, 11, .medium) else if (has_orch) 35 + try b.textWidth(c, orch_label, 11, .medium) else 0,
    );
    const capsule_w = sizes.model + (if (has_effort or has_orch) sizes.option + 1 else 0);
    const capsule_r = Toolbar.button(right_x - capsule_w, toolbar_y, capsule_w);
    const cap_res = try paintUnifiedCapsule(
        f,
        capsule_r,
        sizes.model,
        sizes.option,
        selected,
        current,
        model_label,
        has_effort,
        has_orch,
        effort_level,
        effort_label,
        orch_label,
    );
    s.ctx_rect = .{};
    if (ctx_width > 0) {
        const cr = Toolbar.button(capsule_r.x - ctx_space, toolbar_y, ctx_width);
        try b.telemetry.paintContextPill(f, cr, tel);
    } else {
        s.ctx_pop_open = false;
    }

    // Keyboard shortcut Cmd/Ctrl+M toggles model picker.
    var toggle_picker = cap_res.model_clicked;
    for (c.events.items) |ev| {
        if (ev.input == .key and ev.input.key.mods.primary() and @backingInt(ev.input.key.code) == 'M' and
            !c.hasModal() and (c.layout.focus_trap == null or s.picker_open))
            toggle_picker = true;
    }
    if (!on_host and toggle_picker) {
        const next_open = !s.picker_open;
        closeAllMenus(s);
        s.picker_open = next_open;
        s.picker.row_effort = null;
        if (s.picker_open) {
            try s.search.setText("");
            s.picker.filter = b.id("rail.all");
            s.picker.reveal_selected = true;
            s.model_list.scrollTo(0);
        }
    }
    if (cap_res.effort_clicked and current != null) {
        const next_open = !s.effort_open;
        closeAllMenus(s);
        s.effort_open = next_open;
        if (s.effort_open) {
            s.picker.config_model = modelKey(current.?.choice);
            s.picker.config_effort = null;
            s.picker.card_scroll.scrollTo(0);
        }
    }
    if (!has_effort) s.effort_open = false;
    if (cap_res.orch_clicked) {
        const next_open = !s.orch_open;
        closeAllMenus(s);
        s.orch_open = next_open;
    }
    if (!has_orch) s.orch_open = false;

    // 4c. Compact leading icon controls + inline workspace selector.
    const attach_r = Toolbar.button(r.x + side_pad, toolbar_y, Toolbar.height);
    const att_hit = try c.control(b.id("composer.attach"), attach_r, !on_host);
    const attach_press = try w.ButtonPress.begin(c, b.id("composer.attach"), att_hit);
    try Toolbar.surface(c, attach_r, att_hit, attach_press);
    const ink = toolbarInk(p);
    try c.icon(.paperclip, Toolbar.centered(attach_r, Toolbar.icon_size), if (att_hit.hovered) p.text else ink);
    attach_press.apply(c, attach_r);
    if (att_hit.hovered) try tooltipDelayed(c, attach_r, f.s.tr("Attach files", "添加附件（支持多选）"), 0.5);
    if (att_hit.clicked) try f.emit(.pick_attachments);
    var left_x = attach_r.right() + Toolbar.tool_gap;

    if (show_speed) {
        const kind = classifySpeedTier(tier_opt.tier, tier_opt.name);
        const tr_r = Toolbar.button(left_x, toolbar_y, sizes.tier);
        s.tier_rect = tr_r;
        const t_hit = try c.control(b.id("composer.tier"), tr_r, has_tiers);
        const tier_press = try w.ButtonPress.begin(c, b.id("composer.tier"), .{ .hovered = t_hit.hovered or s.tier_open, .pressed = t_hit.pressed, .clicked = t_hit.clicked });
        if (has_tiers) try Toolbar.surface(c, tr_r, t_hit, tier_press);
        const t_ink = if (!has_tiers or t_hit.hovered or s.tier_open) b.ui.glass.buttonInk(p, .subtle, !has_tiers) else ink;
        const t_icon: w.IconId = switch (kind) {
            .ultra => .rocket,
            .fast => .zap,
            .standard => .gauge,
        };
        try Toolbar.menu(c, tr_r, t_icon, tier_lbl, t_ink, b.id("composer.tier.chev"), s.tier_open);
        tier_press.apply(c, tr_r);
        if (t_hit.hovered and !s.tier_open) {
            const tip = try std.fmt.allocPrint(c.temp(), "{s}: {s} · {s}", .{
                f.s.tr("Speed", "速度"),
                tier_lbl,
                localizedSpeedSubtitle(f.s, kind, tier_opt.description),
            });
            try tooltipDelayed(c, tr_r, tip, 0.35);
        }
        if (t_hit.clicked and has_tiers) {
            const next_open = !s.tier_open;
            closeAllMenus(s);
            s.tier_open = next_open;
        }
        left_x = tr_r.right() + Toolbar.tool_gap;
    } else {
        s.tier_open = false;
        s.tier_rect = .{};
    }

    const pr = Toolbar.button(left_x, toolbar_y, sizes.perm);
    s.perm_rect = pr;
    const p_hit = try c.control(b.id("composer.perm"), pr, !on_host);
    const perm_press = try w.ButtonPress.begin(c, b.id("composer.perm"), .{ .hovered = p_hit.hovered or s.perm_open, .pressed = p_hit.pressed, .clicked = p_hit.clicked });
    try Toolbar.surface(c, pr, p_hit, perm_press);
    const p_ink = if (p_hit.hovered or s.perm_open) b.ui.glass.buttonInk(p, .subtle, false) else ink;
    try Toolbar.menu(c, pr, permission.icon, permission.label, p_ink, b.id("composer.perm.chev"), if (on_host) null else s.perm_open);
    perm_press.apply(c, pr);
    if (c.hovered == b.id("composer.perm") and !s.perm_open) {
        const tip = try std.fmt.allocPrint(c.temp(), "{s}: {s}", .{ f.s.tr("Permissions", "权限"), permission.label });
        try tooltipDelayed(c, pr, tip, 0.35);
    }
    if (p_hit.clicked) {
        const next_open = !s.perm_open;
        closeAllMenus(s);
        s.perm_open = next_open;
    }
    left_x = pr.right();

    if (show_workspace and sizes.workspace > 0) {
        const div_x = left_x + 5;
        try c.divider(rect(div_x, toolbar_y + (Toolbar.height - 14) * 0.5, 1 / c.scale, 14));
        try paintInlineWorkspaceControl(f, div_x + 9, toolbar_y, sizes.workspace, ink);
    } else {
        s.worktree_rect = .{};
        s.worktree_open = false;
    }

    // 6. Compact inline file drag-drop banner + 1.5px accent rim (preserves draft visibility).
    if (f.s.dragging_files) {
        try c.border(dock, 14, b.ui.theme.withAlpha(p.accent, 0.06), p.accent, 1.5);
        const ban = rect(r.x + side_pad, r.y + 8, @max(0, r.w - side_pad * 2), 26);
        try c.border(ban, 8, b.ui.theme.withAlpha(p.accent_surface, 0.94), b.ui.theme.withAlpha(p.accent, 0.45), 1);
        try c.icon(.upload, rect(ban.x + 10, ban.y + 6, 14, 14), p.accent);
        try c.labelWeight(rect(ban.x + 28, ban.y, @max(0, ban.w - 36), ban.h), f.s.tr("Drop files to attach", "松开以添加附件"), 12, .semibold, p.accent, false);
    }

    // 7. Rich Glass Overlays: Permission, Speed tier, Workspace mode, Quick Config (effort), Orchestrator, @chip, Mentions, Model picker.
    if (!on_host and (s.perm_open or w.popoverMounted(c, b.id("composer.perm.menu")))) {
        const active_perm = activePermissionMode(f);
        var items: [perm_modes.len]RichMenuItem = undefined;
        var sel_idx: usize = 0;
        for (perm_modes, 0..) |mode_item, i| {
            items[i] = .{
                .icon = mode_item.icon,
                .title = f.s.tr(mode_item.en, mode_item.zh),
                .subtitle = f.s.tr(mode_item.desc_en, mode_item.desc_zh),
            };
            if (std.ascii.eqlIgnoreCase(mode_item.id, active_perm)) sel_idx = i;
        }
        if (try paintRichMenu(c, b.id("composer.perm.menu"), s.perm_rect, 262, &items, sel_idx, &s.perm_open)) |chosen_idx| {
            const chosen = perm_modes[chosen_idx].id;
            try setOwnedBytes(f.s.allocator, &d.perm_bytes, chosen);
            try f.emit(.{ .set_permission_mode = .{ .thread_id = f.thread.ID, .mode = chosen } });
            c.requestFrame();
        }
    }
    if ((s.tier_open or w.popoverMounted(c, b.id("composer.tier.menu"))) and has_tiers) {
        const tiers = current.?.service_tiers;
        const items = try c.temp().alloc(RichMenuItem, tiers.len);
        const purple = b.ui.theme.hex(if (p.dark) 0xb5a7e8 else 0x6d28d9);
        for (tiers, 0..) |opt, i| {
            const title = localizedSpeedTitle(f.s, opt.tier, opt.name);
            const kind = classifySpeedTier(opt.tier, opt.name);
            items[i] = .{
                .icon = switch (kind) {
                    .ultra => .rocket,
                    .fast => .zap,
                    .standard => .gauge,
                },
                .title = title,
                .subtitle = localizedSpeedSubtitle(f.s, kind, opt.description),
                .tint = switch (kind) {
                    .ultra => purple,
                    .fast => p.accent,
                    .standard => null,
                },
            };
        }
        if (try paintRichMenu(c, b.id("composer.tier.menu"), s.tier_rect, 252, items, tier_index, &s.tier_open)) |chosen_idx| {
            const chosen = tiers[chosen_idx].tier;
            try setOwnedBytes(f.s.allocator, &d.tier_bytes, chosen);
            try f.emit(.{ .set_service_tier = .{ .thread_id = f.thread.ID, .tier = chosen } });
            c.requestFrame();
        }
    }
    if (show_workspace and (s.worktree_open or w.popoverMounted(c, b.id("composer.worktree.menu")))) try workspaceMenu(f);
    if (s.effort_open and has_effort) {
        const eff_catalog = if (full_catalog) catalog else try models.Catalog.init(f, selected, true);
        try picker.quickConfigPopover(f, eff_catalog, current.?, s.effort_rect);
    }
    _ = try w.popover(c, b.id("composer.orch.pop"), s.orch_rect, .{ .w = 340, .h = 204 }, &s.orch_open, orchPopoverContent);
    const chip_id = b.id("composer.chip.pop");
    if (s.chip_config_index == null) s.chip_config_open = false;
    const has_mode = chipModeModel(f) != null;
    const chip_w: f32 = if (has_mode) 320 else 270;
    const chip_h: f32 = if (has_mode) 248 else 188;
    _ = try w.popover(c, chip_id, s.chip_config_anchor, .{ .w = chip_w, .h = chip_h }, &s.chip_config_open, chipConfigContent);
    if (!s.chip_config_open and !w.popoverMounted(c, chip_id)) s.chip_config_index = null;

    if (!s.ctx_rect.isEmpty()) try b.telemetry.contextPopover(f, tel);
    try mentionMenu(f, r);
    if (s.picker_open or w.popoverMounted(c, picker_id)) try picker.paint(f, if (full_catalog) catalog else try models.Catalog.init(f, selected, true));
}

test "composer permission precedence normalizes runtime defaults, saved threads and draft selections" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "permission-test");
    defer store.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    var f = b.Frame{ .c = undefined, .s = &state, .store = &store, .snap = .{} };
    try state.compose.bind(&f);
    try std.testing.expectEqualStrings("full-access", activePermissionMode(&f));
    try std.testing.expectEqual(w.IconId.unlock, findPermissionMode(activePermissionMode(&f)).icon);
    store.settings = try b.p.parse(b.p.SettingsState, a,
        \\{"settings":{"runtimes":{"codex":{"mode":"supervised"}}}}
    );
    try std.testing.expectEqualStrings("approval-required", activePermissionMode(&f));
    f.thread.PermissionMode = " AcCepTEdits ";
    try std.testing.expectEqualStrings("auto-accept-edits", activePermissionMode(&f));
    try setOwnedBytes(a, &state.compose.draft().perm_bytes, "auto");
    try std.testing.expectEqualStrings("auto", activePermissionMode(&f));
    for ([_][]const u8{ "", "unrecognized", "full-access", "bypassPermissions", "bypass" }) |raw| try std.testing.expectEqualStrings("full-access", normalizePermissionMode(raw));
    for ([_][]const u8{ "approval-required", "default", "supervised" }) |raw| try std.testing.expectEqualStrings("approval-required", normalizePermissionMode(raw));
    for ([_][]const u8{ "auto-accept-edits", "accept-edits", "acceptEdits" }) |raw| try std.testing.expectEqualStrings("auto-accept-edits", normalizePermissionMode(raw));
}

test "switching runtime clears stale draft permission on existing threads and new-session reset clears draft options" {
    const a = std.testing.allocator;
    const c = try b.C.init(a, null);
    defer c.deinit();
    var store = try b.Store.init(a, "perm-switch-test");
    defer store.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    try c.beginFrame(900, 500, 1, 1);

    // 1. Existing thread: same-runtime model change keeps pending draft permission,
    // while cross-runtime switch clears it so the daemon's normalized permission wins.
    try store.select("p1", "t1");
    var f = b.Frame{
        .c = c,
        .s = &state,
        .store = &store,
        .snap = .{},
        .thread = .{ .ID = "t1", .ProjectID = "p1", .Runtime = "claude", .Model = "claude-sonnet-4-6", .PermissionMode = "auto" },
    };
    try state.compose.bind(&f);
    try setOwnedBytes(a, &state.compose.draft().perm_bytes, "auto");
    try selectRow(&f, .{ .choice = .{ .runtime = "claude", .model = "claude-opus-4-6" }, .label = "Claude Opus" }, null);
    try std.testing.expectEqualStrings("auto", state.compose.draft().perm_bytes.items);

    try selectRow(&f, .{ .choice = .{ .runtime = "codex", .model = "gpt-5.4" }, .label = "GPT-5.4" }, null);
    try std.testing.expectEqualStrings("", state.compose.draft().perm_bytes.items);
    f.thread.Runtime = "codex";
    f.thread.PermissionMode = "approval-required";
    try std.testing.expectEqualStrings("approval-required", activePermissionMode(&f));

    // 2. New session canvas: cross-runtime switch preserves explicit user choice,
    // and clearNewSessionOptions resets it when starting a fresh session.
    try store.select("p1", "");
    var nf = b.Frame{
        .c = c,
        .s = &state,
        .store = &store,
        .snap = .{},
        .thread = .{ .ID = "", .ProjectID = "p1" },
    };
    try state.compose.bind(&nf);
    try setOwnedBytes(a, &state.compose.draft().perm_bytes, "approval-required");
    try selectRow(&nf, .{ .choice = .{ .runtime = "claude", .model = "claude-sonnet-4-6" }, .label = "Claude Sonnet" }, null);
    try std.testing.expectEqualStrings("approval-required", activePermissionMode(&nf));
    state.compose.clearNewSessionOptions("p1");
    try std.testing.expectEqualStrings("full-access", activePermissionMode(&nf));
    _ = try c.finishFrame(false);
}

test "speed menu and pill resolve stale tiers and aliases against the current model" {
    const tiers = [_]b.p.ServiceTierOption{ .{ .tier = "fast" }, .{ .tier = "standard" }, .{ .tier = "ultrafast" } };
    try std.testing.expectEqual(1, speedIndex(tiers[0..2], "ultrafast"));
    try std.testing.expectEqual(1, speedIndex(&tiers, "default"));
    try std.testing.expectEqual(1, speedIndex(&tiers, "standard"));
    try std.testing.expectEqual(0, speedIndex(&tiers, "priority"));
    try std.testing.expectEqual(2, speedIndex(&tiers, "ultrafast"));
}

test "speed titles and descriptions localize provider names and both fast multipliers" {
    var state = try b.WorkbenchState.init(std.testing.allocator);
    defer state.deinit();
    state.language = .zh_CN;
    try std.testing.expectEqualStrings("标准", localizedSpeedTitle(&state, "standard", "Standard"));
    try std.testing.expectEqualStrings("快速", localizedSpeedTitle(&state, "priority", "Fast"));
    try std.testing.expectEqualStrings("极速", localizedSpeedTitle(&state, "ultrafast", "Ultrafast"));
    try std.testing.expectEqualStrings("默认速度", localizedSpeedSubtitle(&state, .standard, "Balanced default speed tier"));
    try std.testing.expectEqualStrings("2 倍速度，消耗更多额度", localizedSpeedSubtitle(&state, .fast, "2x speed, increased usage"));
    try std.testing.expectEqualStrings("1.5 倍速度，用量更多", localizedSpeedSubtitle(&state, .fast, "Priority queue"));
    try std.testing.expectEqualStrings("极速响应，适合对延迟敏感的工作", localizedSpeedSubtitle(&state, .ultra, "Fastest responses"));
    state.language = .en;
    try std.testing.expectEqualStrings("2x speed, increased usage", localizedSpeedSubtitle(&state, .fast, "2x speed"));
    try std.testing.expectEqualStrings("Ultrafast", localizedSpeedTitle(&state, "turbo", "Custom name"));
}

test "crossAgentNotice distinguishes fresh handoff vs saved native session resume" {
    const a = std.testing.allocator;
    var store = try b.Store.init(a, "cross-agent-notice");
    defer store.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    const history = [_]b.p.Entry{
        .{ .ID = "e1", .RunID = "r1", .Runtime = "codex", .Kind = "input", .Text = "hello" },
        .{ .ID = "e2", .RunID = "r1", .Runtime = "codex", .Kind = "assistant", .Text = "hi" },
    };
    var f = b.Frame{
        .c = undefined,
        .s = &state,
        .store = &store,
        .snap = .{ .Timeline = &history },
        .thread = .{ .ID = "t1", .Runtime = "codex", .ProviderID = "codex-sid-1" },
        .thread_model = .{ .runtime = "codex", .model = "gpt-5.4" },
    };
    try state.compose.bind(&f);

    // Same runtime -> no notice.
    try std.testing.expect(crossAgentNotice(&f) == null);

    // Switch to Claude with no saved Claude native session -> .handoff notice.
    f.thread.Runtime = "claude";
    f.thread.ProviderID = "";
    f.thread_model = .{ .runtime = "claude", .model = "claude-sonnet-4-6" };
    const n1 = crossAgentNotice(&f) orelse return error.MissingHandoffNotice;
    try std.testing.expectEqual(.handoff, n1.kind);
    try std.testing.expectEqualStrings("codex", n1.from_runtime);
    try std.testing.expectEqualStrings("claude", n1.to_runtime);

    // Once Claude has a saved session in RuntimeSessions -> .resume_native notice.
    var rs = b.p.Map(b.p.String){};
    defer rs.map.deinit(a);
    try rs.map.put(a, "claude", "claude-sid-9");
    f.thread.RuntimeSessions = rs;
    const n2 = crossAgentNotice(&f) orelse return error.MissingResumeNotice;
    try std.testing.expectEqual(.resume_native, n2.kind);
}

test "composer circles share space without overlapping on rapid draft and run changes" {
    const t = std.testing;
    const c = try b.C.init(t.allocator, null);
    defer c.deinit();
    var strip = ActionStrip{};
    var prior: f32 = 0;
    for (0..80) |i| {
        try c.beginFrame(900, 500, 1, 1 + @as(f64, @floatFromInt(i)) / 60);
        const running = i >= 1 and i < 25;
        const ready = (i >= 4 and i < 10) or (i >= 13 and i < 35);
        const pose = strip.sample(c, running, ready, ready and running);
        const circles = pose.circles(580, 20);
        try t.expect(circles.stop.right() <= circles.send.x + 0.001);
        try t.expectApproxEqAbs(@as(f32, 580), circles.send.right(), 0.001);
        try t.expectApproxEqAbs(Toolbar.height * (1 + pose.pair), circles.send.w + circles.stop.w, 0.001);
        try t.expect(pose.steer <= pose.pair and pose.pair <= pose.stop);
        try t.expect(@abs(prior - pose.pair) < 0.35);
        prior = pose.pair;
        _ = try c.finishFrame(false);
    }
    try t.expectEqual(0, c.animationRate());
    c.scheduler.reduce_motion = true;
    try c.beginFrame(900, 500, 1, 3);
    const full = strip.sample(c, true, true, true);
    try t.expect(full.steer == 1 and full.stop == 1 and full.pair == 1);
    try t.expectEqual(0, c.animationRate());
    _ = try c.finishFrame(false);
}

test "composer persistent infinity icon stays vertically centered on the capsule and brand axis" {
    const t = std.testing;
    const theme = b.ui.theme;
    const View = struct {
        f: *b.Frame,
        row: models.Row,
        compact_right: bool = false,
        fn draw(c: *b.C, area: b.R) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            self.f.c = c;
            try c.box(area, 0, c.palette.canvas);
            const left_w: f32 = 148;
            const right_w: f32 = if (self.compact_right) Toolbar.height else 84;
            _ = try paintUnifiedCapsule(
                self.f,
                Toolbar.button(16, 20, left_w + 1 + right_w),
                left_w,
                right_w,
                self.row.choice,
                self.row,
                self.row.label,
                true,
                false,
                "persistent",
                "持续",
                "",
            );
        }
    };
    const tester = try b.ui.tester.Tester.init(t.allocator, 320, 72, true);
    defer tester.deinit();
    var store = try b.Store.init(t.allocator, "");
    defer store.deinit();
    var work = try b.WorkbenchState.init(t.allocator);
    defer work.deinit();
    var f = b.Frame{ .c = tester.ctx, .s = &work, .store = &store, .snap = .{} };
    const row = models.Row{
        .choice = .{ .runtime = "codex", .model = "gpt-6.3-astra" },
        .label = "GPT-6.3-Astra",
        .levels = &.{ "low", "medium", "high", "persistent" },
    };
    var view = View{ .f = &f, .row = row };
    tester.setView(View.draw, &view);
    tester.ctx.scheduler.reduce_motion = true;
    const cap_mid_y: f32 = 20 + Toolbar.height * 0.5;
    for ([_]bool{ false, true }) |compact| {
        view.compact_right = compact;
        for (std.enums.values(theme.Preset)) |preset| {
            for ([_]bool{ false, true }) |dark| {
                tester.ctx.palette = theme.palette(preset, dark);
                try tester.advance(16);
                // Verify the emitted vector icon quads inside the right segment are centered on cap_mid_y.
                const r_right = work.compose.effort_rect;
                var inf_rect: ?b.R = null;
                var brand_rect: ?b.R = null;
                for (tester.ctx.scene.items.items) |item| {
                    const q = item.i.rect;
                    const ix = q[0];
                    const iy = q[1];
                    const iw = q[2];
                    const ih = q[3];
                    if (ix < r_right.x - 0.5 or ix + iw > r_right.right() + 0.5) continue;
                    if (@abs(iw - 12) < 0.2 and @abs(ih - 12) < 0.2) brand_rect = rect(ix, iy, iw, ih);
                    if (@abs(iw - 16) < 0.2 and @abs(ih - 16) < 0.2) inf_rect = rect(ix, iy, iw, ih);
                }
                const inf = inf_rect orelse return error.MissingInfinityIcon;
                try t.expectApproxEqAbs(cap_mid_y, inf.y + inf.h * 0.5, 0.01);
                if (!compact) {
                    const br = brand_rect orelse return error.MissingBrandIcon;
                    try t.expectApproxEqAbs(cap_mid_y, br.y + br.h * 0.5, 0.01);
                    try t.expectApproxEqAbs(br.y + br.h * 0.5, inf.y + inf.h * 0.5, 0.01);
                    try t.expect(inf.x >= br.right() + 3.9);
                }
                // Verify GPU-rendered ink vertical centroid of the infinity icon matches cap_mid_y within 0.5px.
                const pixels = try tester.readbackBGRA(t.allocator);
                defer t.allocator.free(pixels);
                const ink = b.ui.effort_slider.persistentInk(tester.ctx.palette);
                const tr = ink[0] * 255.0;
                const tg = ink[1] * 255.0;
                const tb = ink[2] * 255.0;
                const x0: usize = @intFromFloat(@floor(inf.x));
                const x1: usize = @intFromFloat(@ceil(inf.right()));
                const y0: usize = @intFromFloat(@floor(inf.y));
                const y1: usize = @intFromFloat(@ceil(inf.bottom()));
                // Sample local background right above the icon inside the capsule.
                const bg_idx = ((y0 * 320) + (x0 + x1) / 2) * 4;
                const bg_b: f32 = @floatFromInt(pixels[bg_idx]);
                const bg_g: f32 = @floatFromInt(pixels[bg_idx + 1]);
                const bg_r: f32 = @floatFromInt(pixels[bg_idx + 2]);
                var w_sum: f32 = 0;
                var y_sum: f32 = 0;
                for (y0..y1) |py| {
                    for (x0..x1) |px| {
                        const idx = (py * 320 + px) * 4;
                        const pb: f32 = @floatFromInt(pixels[idx]);
                        const pg: f32 = @floatFromInt(pixels[idx + 1]);
                        const pr: f32 = @floatFromInt(pixels[idx + 2]);
                        const dist_bg = @abs(pr - bg_r) + @abs(pg - bg_g) + @abs(pb - bg_b);
                        const dist_ink = @abs(pr - tr) + @abs(pg - tg) + @abs(pb - tb);
                        if (dist_bg > 18 and dist_ink < dist_bg * 3.5) {
                            w_sum += dist_bg;
                            y_sum += (@as(f32, @floatFromInt(py)) + 0.5) * dist_bg;
                        }
                    }
                }
                try t.expect(w_sum > 200);
                try t.expectApproxEqAbs(cap_mid_y, y_sum / w_sum, 0.5);
            }
        }
    }
}
