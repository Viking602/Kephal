//! Git log data borrows the daemon snapshot. Selection uses commit or item
//! identity so a refreshed list can reorder without redirecting an action.
const std = @import("std");
const ui = @import("ui");
const core = @import("core");
const protocol = @import("app").protocol;
const diff = @import("files_diff.zig");
const ws = @import("mod.zig");
const tr = ws.tr;
const Sink = ws.ActionSink;
const w = ui.widgets;
const rect = w.rect;
const C = w.UiContext;
const List = core.virtual_list.VirtualList;
const Editor = core.editor_core.EditorCore;
const str = []const u8;

pub const HubTab = enum { pull_requests, issues, checks };
pub const ItemKey = struct { kind: HubTab, number: i64 };
pub const Status = enum {
    open,
    merged,
    draft,
    closed,
    passed,
    failed,
    running,
    fn label(s: Status, lang: ws.Language) str {
        return switch (s) {
            .open => tr(lang, "Open", "开放"),
            .merged => tr(lang, "Merged", "已合并"),
            .draft => tr(lang, "Draft", "草稿"),
            .closed => tr(lang, "Closed", "已关闭"),
            .passed => tr(lang, "Passed", "已通过"),
            .failed => tr(lang, "Failed", "失败"),
            .running => tr(lang, "Running", "运行中"),
        };
    }
    fn tone(s: Status) w.Tone {
        return switch (s) {
            .open, .passed => .success,
            .draft => .neutral,
            .closed, .failed => .danger,
            .merged => .accent,
            .running => .warning,
        };
    }
};
pub const Comment = struct { author: str, body: str };
pub const Item = struct {
    number: i64,
    title: str,
    status: Status,
    author: str = "",
    updated_at: str = "",
    body: str = "",
    comments: []const Comment = &.{},
};

fn id(comptime name: str) u64 {
    return std.hash.Wyhash.hash(0, "workspace.git." ++ name);
}
pub const ids = struct {
    pub const branch = id("branches");
    pub const push = id("sync.Push");
    pub const pull = id("sync.Pull");
    pub const fetch = id("sync.Fetch");
    pub const log = id("log");
    pub const preview = id("preview");
    pub const hub_tabs = id("hub.tabs");
    pub const items = id("hub.items");
    pub const comment = id("hub.comment");
    pub const submit = id("hub.submit");
    pub const merge = id("hub.merge");
    pub const approve = id("hub.approve");
    pub const close = id("hub.close");
};
pub fn commitId(hash: str) u64 {
    return std.hash.Wyhash.hash(ids.log, hash);
}
pub fn itemId(key: ItemKey) u64 {
    return std.hash.Wyhash.hash(w.childId(ids.items, @backingInt(key.kind)), std.mem.asBytes(&key.number));
}

pub const State = struct {
    language: ws.Language = .en,
    allocator: std.mem.Allocator,
    log: protocol.GitLogResult = .{},
    pull_requests: []const Item = &.{},
    issues: []const Item = &.{},
    checks: []const Item = &.{},
    hub_tab: HubTab = .pull_requests,
    selected_item: ?ItemKey = null,
    selected_commit: ?u64 = null,
    commit_index: usize = 0,
    branch_open: bool = false,
    preview: diff.DiffView,
    preview_ready: bool = false,
    preview_file: usize = 0,
    preview_menu: bool = false,
    commit_list: List,
    hub_list: List,
    detail_offset: f32 = 0,
    drafts: std.AutoHashMapUnmanaged(ItemKey, Editor) = .empty,

    pub fn init(a: std.mem.Allocator) State {
        var s: State = .{ .allocator = a, .preview = diff.DiffView.init(a), .commit_list = .init(a), .hub_list = .init(a) };
        s.commit_list.setEstimatedHeight(58);
        s.hub_list.setEstimatedHeight(62);
        return s;
    }
    pub fn deinit(s: *State) void {
        var iter = s.drafts.valueIterator();
        while (iter.next()) |e| e.deinit();
        s.drafts.deinit(s.allocator);
        s.commit_list.deinit();
        s.hub_list.deinit();
        s.preview.deinit();
        s.* = undefined;
    }
    /// Discard a late response if the selection changed during the request.
    pub fn setCommitPatch(s: *State, hash: str, raw: str) !bool {
        if (s.selected_commit != commitId(hash)) return false;
        try s.preview.setPatch(raw);
        s.preview_ready = true;
        s.preview_file = 0;
        return true;
    }
    fn items(s: *const State) []const Item {
        return switch (s.hub_tab) {
            .pull_requests => s.pull_requests,
            .issues => s.issues,
            .checks => s.checks,
        };
    }
    fn reconcileCommit(s: *State, commits: []const protocol.GitCommitInfo) void {
        const selected = s.selected_commit orelse return;
        if (s.commit_index < commits.len and commitId(commits[s.commit_index].hash) == selected) return;
        for (commits, 0..) |commit, i| {
            if (commitId(commit.hash) == selected) {
                s.commit_index = i;
                return;
            }
        }
        s.selected_commit = null;
        s.preview_ready = false;
        s.preview_menu = false;
    }
    fn draft(s: *State, key: ItemKey) !*Editor {
        const entry = try s.drafts.getOrPut(s.allocator, key);
        if (!entry.found_existing) {
            errdefer _ = s.drafts.remove(key);
            entry.value_ptr.* = try Editor.init(s.allocator, .{});
        }
        return entry.value_ptr;
    }
};

const Rows = struct { state: *State, sink: Sink };
fn rows(c: *C) *Rows {
    return @ptrCast(@alignCast(c.user_data.?));
}

fn rowSurface(c: *C, r: w.Rect, interaction: w.Interaction, selected: bool) !void {
    if (selected or interaction.hovered or interaction.focused) {
        try c.border(r.inset(.all(2)), 8, if (selected) c.palette.accent_surface else c.palette.surface_hover, if (interaction.focused) c.palette.focus else c.palette.border_subtle, 1);
    }
}
fn dateLabel(c: *C, unix: i64) !str {
    if (unix <= 0 or unix > 253402300799) return "";
    const time = std.time.epoch.EpochSeconds{ .secs = @intCast(unix) };
    const year = time.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    return std.fmt.allocPrint(c.temp(), "{d}-{d:0>2}-{d:0>2}", .{ year.year, @backingInt(month.month), month.day_index + @as(u8, 1) });
}
fn commitRow(c: *C, index: usize, row: w.Rect) !void {
    const data = rows(c);
    const s = data.state;
    const entry = s.log.commits.?[index];
    const handle = commitId(entry.hash);
    const interaction = try c.control(handle, row, true);
    if (interaction.clicked) {
        s.commit_index = index;
        s.selected_commit = if (s.selected_commit == handle) null else handle;
        s.preview_ready = false;
        s.preview_menu = false;
        if (s.selected_commit != null) data.sink.emit(.{ .git_action = .{ .inspect_commit = entry.hash } });
        c.requestFrame();
    }
    try rowSurface(c, row, interaction, s.selected_commit == handle);
    const x = row.x + 28;
    try c.box(rect(row.x + 13, row.y, 1, row.h), 0, c.palette.border);
    try c.box(rect(row.x + 10, row.y + 14, 7, 7), 4, if (entry.is_head) c.palette.accent else c.palette.text_subtle);
    try c.label(rect(x, row.y + 2, row.right() - x - 16, 25), entry.subject, 14, c.palette.text, false);
    const hash = if (entry.short_hash.len > 0) entry.short_hash else entry.hash[0..@min(8, entry.hash.len)];
    const hash_width = @min(88, ui.scene.number(hash.len) * 7 + 12);
    try w.badge(c, rect(x, row.y + 30, hash_width, 18), hash, .neutral);
    var right = row.right() - 16;
    const refs = entry.refs orelse &.{};
    var i = refs.len;
    while (i != 0) {
        i -= 1;
        const ref = refs[i];
        const width = @min(104, 14 + ui.scene.number(ref.name.len) * 6);
        if (right - width < x + hash_width + 100) break;
        right -= width;
        try w.badge(c, rect(right, row.y + 30, width, 18), ref.name, if (std.mem.eql(u8, ref.kind, "tag")) .warning else .accent);
        right -= 5;
    }
    const date = try dateLabel(c, entry.author_unix);
    const meta = if (date.len == 0) entry.author_name else try std.fmt.allocPrint(c.temp(), "{s}  {s}", .{ entry.author_name, date });
    try c.label(rect(x + hash_width + 7, row.y + 27, right - x - hash_width - 7, 24), meta, 12, c.palette.text_muted, false);
}

fn syncButtons(c: *C, r: w.Rect, s: *State, sink: Sink) !void {
    const branches = s.log.branches orelse &.{};
    const labels = try c.temp().alloc(str, branches.len);
    var current: usize = branches.len;
    for (branches, labels, 0..) |b, *label, i| {
        label.* = b.name;
        if (b.current or std.mem.eql(u8, s.log.current_branch, b.name)) current = i;
    }
    const width = @min(68, (r.w - 16) / 5);
    const branch_rect = rect(r.x + 8, r.y + 5, @min(220, r.w - width * 3 - 24), 30);
    if (branches.len > 0) {
        // A detached HEAD is a distinct selection in the branch menu.
        const options = if (current == branches.len) try std.mem.concat(c.temp(), str, &.{ labels, &.{if (s.log.detached) tr(s.language, "Detached HEAD", "分离的 HEAD") else tr(s.language, "Switch branch", "切换分支")} }) else labels;
        const pick = try w.dropdown(c, ids.branch, branch_rect, options, current, &s.branch_open);
        if (pick.changed and pick.index < branches.len) sink.emit(.{ .git_checkout = branches[pick.index] });
    } else {
        try c.label(branch_rect, if (s.log.current_branch.len != 0) s.log.current_branch else tr(s.language, "Branches", "分支"), 13, c.palette.text_muted, false);
    }
    inline for (.{ tr(s.language, "Push", "推送"), tr(s.language, "Pull", "拉取"), tr(s.language, "Fetch", "获取") }, .{ .push, .pull, .fetch }, .{ ids.push, ids.pull, ids.fetch }, 0..) |label, command, control, i| {
        const tile = rect(r.right() - 8 - width * @as(f32, 3 - i), r.y + 5, width - 2, 30);
        if ((try w.button(c, control, tile, .{ .label = label, .variant = .ghost, .disabled = !s.log.is_git })).clicked)
            sink.emit(.{ .git_sync = command });
    }
}

pub fn paintLog(c: *C, r: w.Rect, s: *State, sink: Sink) !void {
    try syncButtons(c, r, s, sink);
    const body = rect(r.x, r.y + 42, r.w, r.h - 42);
    const commits = s.log.commits orelse &.{};
    s.reconcileCommit(commits);
    if (commits.len == 0) {
        _ = try w.emptyState(c, body, .git_commit, tr(s.language, "No commits", "暂无提交"), "", "");
        return;
    }
    const previous_data = c.user_data;
    var data = Rows{ .state = s, .sink = sink };
    c.user_data = &data;
    defer c.user_data = previous_data;
    const height = if (s.selected_commit != null) @floor(body.h * 0.50) else body.h;
    try w.virtualListView(c, ids.log, rect(body.x, body.y, body.w, height), &s.commit_list, commits.len, commitRow);
    if (s.selected_commit == null or height >= body.h) return;
    const panel = rect(body.x, body.y + height, body.w, body.h - height);
    try w.divider(c, rect(panel.x, panel.y, panel.w, 1), false);
    if (s.preview_ready) {
        const file_names = try s.preview.fileNames(c.temp());
        if (file_names.len == 0) {
            try c.label(panel, tr(s.language, "No changed files", "没有已更改文件"), 13, c.palette.text_muted, true);
            return;
        }
        const header = rect(panel.x + 8, panel.y + 4, @min(panel.w - 16, 380), 27);
        if (file_names.len > 1) {
            const pick = try w.dropdownWithIcons(c, id("preview.files"), header, file_names, s.preview_file, &s.preview_menu, .files);
            if (pick.changed) s.preview.scroll = 0;
            s.preview_file = pick.index;
        } else {
            try c.fileIcon(file_names[0], rect(header.x, header.y + 5.5, 16, 16));
            try c.label(header.inset(.{ .left = 21 }), file_names[0], 13, c.palette.text, false);
        }
        try diff.paintDiff(c, rect(panel.x, header.bottom() + 3, panel.w, panel.h - 34), &s.preview, s.preview_file, false, ids.preview, s.language);
    } else try c.label(panel, tr(s.language, "Loading commit diff…", "正在加载提交差异…"), 13, c.palette.text_muted, true);
}

fn hubRow(c: *C, index: usize, r: w.Rect) !void {
    const s = rows(c).state;
    const item = s.items()[index];
    const key = ItemKey{ .kind = s.hub_tab, .number = item.number };
    const hit = try c.control(itemId(key), r, true);
    if (hit.clicked) {
        s.selected_item = key;
        s.detail_offset = 0;
        c.requestFrame();
    }
    const selected = if (s.selected_item) |k| std.meta.eql(k, key) else false;
    try rowSurface(c, r, hit, selected);
    try w.badge(c, rect(r.x + 10, r.y + 11, 55, 18), item.status.label(s.language), item.status.tone());
    try c.label(rect(r.x + 74, r.y + 6, r.w - 90, 24), item.title, 14, c.palette.text, false);
    const meta = try std.fmt.allocPrint(c.temp(), "#{d}  {s}  {s}", .{ item.number, item.author, item.updated_at });
    try c.label(rect(r.x + 74, r.y + 30, r.w - 90, 21), meta, 12, c.palette.text_muted, false);
}

fn paragraph(c: *C, r: w.Rect, top: f32, bytes: str, muted: bool) !f32 {
    if (bytes.len == 0) return 0;
    var layout = try c.text.layoutLines(c.temp(), bytes, .{ .px = 13 * c.scale }, @max(1, r.w * c.scale), .word, false);
    defer layout.deinit();
    const height = layout.metrics.height / c.scale;
    if (top + height >= r.y and top <= r.bottom())
        try layout.emitGlyphs(c.scene, r.x * c.scale, top * c.scale, if (muted) c.palette.text_muted else c.palette.text);
    return height + 6;
}
fn conversation(c: *C, region: w.Rect, s: *State, item: Item) !void {
    if (region.isEmpty()) return;
    const area = region.inset(.symmetric(10, 0));
    const wheel_id = id("hub.conversation");
    const prev = c.layer.wheel;
    c.layer.wheel = wheel_id;
    defer c.layer.wheel = prev;
    try c.region(wheel_id, region, false, .default);
    for (c.events.items) |ev| {
        if (ev.target == wheel_id and ev.input == .scroll) s.detail_offset = @max(0, s.detail_offset + ev.input.scroll.dy);
    }
    try c.scene.pushClip(c.pixels(area), 0);
    defer c.scene.popClip() catch unreachable;
    const start = area.y - s.detail_offset;
    var y = start;
    y += try paragraph(c, area, y, item.body, false);
    for (item.comments) |comment| {
        y += try paragraph(c, area, y + 4, comment.author, true) + 4;
        y += try paragraph(c, area, y, comment.body, false);
    }
    const clamped = @min(s.detail_offset, @max(0, y - start - area.h));
    if (clamped != s.detail_offset) {
        s.detail_offset = clamped;
        c.requestFrame();
    }
}

fn drawer(c: *C, r: w.Rect, s: *State, key: ItemKey, item: Item, sink: Sink) !void {
    try c.box(r, 0, c.palette.panel_opaque);
    try w.divider(c, rect(r.x, r.y, 1, r.h), true);
    const inner = r.inset(.all(9));
    try c.label(rect(inner.x, inner.y, inner.w - 30, 29), item.title, 15, c.palette.text, false);
    if ((try w.iconButton(c, id("hub.dismiss"), rect(inner.right() - 28, inner.y, 28, 28), .x, .{ .tooltip = tr(s.language, "Close details", "关闭详情") })).clicked) {
        s.selected_item = null;
        c.requestFrame();
        return;
    }
    try w.badge(c, rect(inner.x, inner.y + 32, 58, 20), item.status.label(s.language), item.status.tone());
    const byline = try std.fmt.allocPrint(c.temp(), "#{d}  {s}", .{ item.number, item.author });
    try c.label(rect(inner.x + 65, inner.y + 31, inner.w - 65, 22), byline, 12, c.palette.text_muted, false);
    const actionable = key.kind != .checks;
    const bottom = inner.bottom();
    const content_top = inner.y + 65;
    try conversation(c, rect(r.x, content_top, r.w, bottom - content_top - if (actionable) @as(f32, 122) else 0), s, item);
    if (!actionable) return;
    const edit = try s.draft(key);
    const box = rect(inner.x, @max(content_top, bottom - 120), inner.w, 52);
    var shortcut = false;
    for (c.events.items) |*e| {
        if (e.target == ids.comment and e.input == .key and e.input.key.code == .enter and e.input.key.mods.ctrl) {
            shortcut = true;
            e.target = null;
        }
    }
    _ = try w.textArea(c, ids.comment, box, edit, .{ .placeholder = tr(s.language, "Write a comment…", "撰写评论…") });
    const bytes = std.mem.trim(u8, edit.text(), " \r\n\t");
    const open = item.status == .open or item.status == .draft;
    const comment_btn = rect(inner.right() - @min(inner.w, 92), box.bottom() + 4, @min(inner.w, 92), 27);
    const send = try w.button(c, ids.submit, comment_btn, .{ .label = tr(s.language, "Comment", "评论"), .variant = .primary, .disabled = bytes.len == 0 });
    if ((send.clicked or shortcut) and bytes.len != 0) {
        sink.emit(.{ .github_comment = .{ .item = key, .text = bytes } });
        try edit.setText("");
        c.requestFrame();
    }
    if (!open) return;
    const y = comment_btn.bottom() + 7;
    const bw = @min(82, (inner.w - 8) / 3);
    if (key.kind == .pull_requests) {
        if ((try w.button(c, ids.merge, rect(inner.x, y, bw, 28), .{ .label = tr(s.language, "Merge", "合并"), .variant = .accent_pill, .disabled = item.status == .draft })).clicked)
            sink.emit(.{ .github_merge_pr = item.number });
        if ((try w.button(c, ids.approve, rect(inner.x + bw + 4, y, bw, 28), .{ .label = tr(s.language, "Approve", "批准") })).clicked)
            sink.emit(.{ .github_approve_pr = item.number });
    }
    if ((try w.button(c, ids.close, rect(inner.right() - bw, y, bw, 28), .{ .label = tr(s.language, "Close", "关闭"), .variant = .ghost })).clicked)
        sink.emit(.{ .github_close = key });
}

pub fn paintHub(c: *C, r: w.Rect, s: *State, sink: Sink) !void {
    const bar = rect(r.x + 8, r.y + 5, @min(r.w - 16, 404), 33);
    const pick = try w.segmentedControl(c, ids.hub_tabs, bar, &.{ tr(s.language, "Pull requests", "拉取请求"), tr(s.language, "Issues", "议题"), tr(s.language, "CI checks", "CI 检查") }, @backingInt(s.hub_tab));
    if (pick.changed) {
        s.hub_tab = @fromBackingInt(@intCast(pick.index));
        s.selected_item = null;
        s.hub_list.scrollTo(0);
    }
    const body = rect(r.x, r.y + 44, r.w, r.h - 44);
    const items = s.items();
    if (items.len == 0) {
        s.selected_item = null;
        _ = try w.emptyState(c, body, .inbox, switch (s.hub_tab) {
            .pull_requests => tr(s.language, "No pull requests", "暂无拉取请求"),
            .issues => tr(s.language, "No issues", "暂无议题"),
            .checks => tr(s.language, "No CI checks", "暂无 CI 检查"),
        }, "", "");
        return;
    }
    var detail: ?Item = null;
    if (s.selected_item) |key| {
        if (key.kind == s.hub_tab) for (items) |item| {
            if (item.number == key.number) {
                detail = item;
                break;
            }
        };
        if (detail == null) s.selected_item = null;
    }
    const side = if (detail != null) (if (r.w < 540) r.w else @min(480, @floor(r.w * 0.52))) else 0;
    const list_area = rect(body.x, body.y, body.w - side, body.h);
    if (!list_area.isEmpty()) {
        const prev = c.user_data;
        var data = Rows{ .state = s, .sink = sink };
        c.user_data = &data;
        defer c.user_data = prev;
        try w.virtualListView(c, ids.items, list_area, &s.hub_list, items.len, hubRow);
    }
    if (detail) |item| {
        // If another row was chosen this frame, postpone its drawer by one
        // frame so the composer and all actions use the same identity.
        if (s.selected_item) |key| {
            if (key.number == item.number)
                try drawer(c, rect(body.right() - side, body.y, side, body.h), s, key, item, sink);
        }
    }
}
