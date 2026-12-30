//! The sidebar borrows a projection for one frame. A remote row always
//! carries its grant, even when two computers use the same thread ID.
const std = @import("std");
const b = @import("mod.zig");
const w = b.w;
const t = b.p.Tailnet;
const rect = b.rect;
const Str = []const u8;

pub const Action = union(enum) {
    local,
    operate: b.remote.Operation,
    settings,
    discover,
    automatic,
    enable: t.Mode,
    match: t.MatchParams,
    new_current,
    expand: Str,
    retry_catalog: Str,
    create: struct { peer_id: Str, project_id: Str },
    select: struct { peer_id: Str, thread_id: Str },
};

pub const View = struct {
    status: t.Status = .{},
    groups: []const Group = &.{},
    tree_revision: u64 = 0,
    new_project: Str = "",
    host: ?t.Peer = null,
    threads: []const t.Conversation = &.{},
    projects: []const t.Project = &.{},
    thread_id: Str = "",
    loading: bool = false,
    busy: bool = false,
    failure: Str = "",
    offline: bool = false,
    conversation: b.remote.Conversation = .{},
    revision: u64 = 0,
    fetching: bool = false,
    ready: bool = false,
    can_send: bool = false,
    history_loading: bool = false,
    history_failed: bool = false,
    attention: bool = false,
    queued: bool = false,
    enabled: bool = false,

    pub fn pending(v: View) ?t.Match {
        if (v.status.matches.len == 0 or !v.status.anyNetworkEnabled()) return null;
        for (v.status.matches) |p| if (!p.outgoing) return p;
        return v.status.matches[0];
    }

    fn network(v: View, mode: t.Mode) t.Network {
        for (v.status.networks) |n| if (n.mode == mode) return n;
        return .{ .mode = mode };
    }
};

pub const State = struct {
    local_closed: bool = false,
    projects_open: bool = false,
    delivery_anchor: b.R = .{},
    delivery_open: bool = false,
};

/// Each independently expanded device owns its catalog. The selected
/// transcript can change without invalidating any other device's rows.
pub const Group = struct {
    pub const Notice = enum { loading, waiting, no_reply, offline, denied, unavailable };

    peer_id: Str,
    node_id: Str,
    scope: Str,
    ticket: u64 = 0,
    started_at: f64 = 0,
    next_refresh: f64 = 0,
    failed: bool = false,
    notice: Notice = .loading,
    snapshot: ?std.json.Parsed(t.Snapshot) = null,
    catalog: b.remote.Catalog = .{},

    pub fn deinit(g: *Group, a: std.mem.Allocator) void {
        if (g.snapshot) |snap| snap.deinit();
        a.free(g.peer_id);
        a.free(g.node_id);
        a.free(g.scope);
    }
};

/// Discovery is a hint. A manual pairing may use a custom service port.
pub fn advertised(status: t.Status, peer: t.Peer) bool {
    for (status.networks) |n| {
        if (n.mode != peer.mode or !n.enabled) continue;
        for (n.peers) |dev| {
            if (dev.usable and b.same(dev.node_id, peer.node_id) and b.same(dev.id, peer.device_id)) return true;
        }
    }
    return false;
}

pub const Choice = struct {
    group: ?*const Group = null,
    catalog: b.remote.Catalog = .{},
    projects: []const t.Project = &.{},
    threads: []const t.Conversation = &.{},
    can_create: bool = false,
    mode: t.Mode,
    node_id: Str,
    device_id: Str,
    name: Str,
    peer_id: Str = "",
    online: bool = false,
    control: bool = false,
};

/// A paired route takes precedence over duplicate discovery on another
/// network. Keep different grants separate, including their scopes.
pub fn choices(a: std.mem.Allocator, v: View) ![]const Choice {
    if (!v.status.anyNetworkEnabled()) return &.{};
    var list: std.ArrayList(Choice) = .empty;
    for (v.status.peers) |p| {
        if (!p.outgoing or p.pending) continue;
        const n = v.network(p.mode);
        try list.append(a, .{
            .mode = p.mode,
            .node_id = p.node_id,
            .device_id = p.device_id,
            .peer_id = p.peer_id,
            .name = b.fallback(p.name, p.device_id),
            .online = advertised(v.status, p),
            .control = p.control,
            .can_create = p.control and p.thread_id.len == 0 and n.enabled,
        });
        const item = &list.items[list.items.len - 1];
        for (v.groups) |*g| {
            if (!b.same(g.peer_id, p.peer_id) or !b.same(g.node_id, p.node_id)) continue;
            item.group = g;
            // A live conversation carries the same catalog and newer run states.
            if (v.host != null and b.same(v.host.?.peer_id, p.peer_id) and v.conversation.key.len != 0 and !v.offline and !v.fetching) {
                item.catalog = .{ .projects = v.conversation.projects, .threads = v.conversation.threads };
                item.projects = v.projects;
                item.threads = v.threads;
            } else if (g.snapshot) |snap| {
                item.catalog = g.catalog;
                item.projects = snap.value.Projects;
                item.threads = snap.value.Threads;
            }
            break;
        }
    }
    for (v.status.networks) |n| {
        if (!n.enabled or !b.same(n.state, "online")) continue;
        next: for (n.peers) |dev| {
            if (dev.node_id.len == 0 or !dev.usable or b.same(dev.node_id, v.status.node_id)) continue;
            for (list.items) |old| if (b.same(old.node_id, dev.node_id) and (old.mode == n.mode or old.online)) continue :next;
            try list.append(a, .{ .mode = n.mode, .node_id = dev.node_id, .device_id = dev.id, .name = b.fallback(dev.name, dev.id), .online = true });
        }
    }
    return list.items;
}

fn emit(f: *b.Frame, action: Action) !void {
    try f.emit(.{ .machine = action });
    f.c.requestFrame();
}

fn highlight(c: *b.C, id: u64, r: b.R, selected: bool, enabled: bool) !bool {
    const hit = try c.control(id, r, enabled);
    if (selected or hit.hovered) try b.ui.glass.paintGlassRowHighlight(c, r, 8, if (selected) 1 else 0, 1);
    if (hit.focused and c.focus_visible) try c.border(r, 8, @splat(0), c.palette.focus, 1.5);
    return hit.clicked and enabled;
}

/// Device headings are ordinary rows in the project list. Expansion is
/// independent of selection and never changes the chat or its draft.
pub fn heading(f: *b.Frame, device: ?Choice, r: b.R) !void {
    const s = f.s;
    const c = f.c;
    const v = s.machines;
    const item = device orelse Choice{ .mode = .lan, .node_id = "", .device_id = "", .name = s.tr("This computer", "本机") };
    const local = device == null;
    const paired = item.peer_id.len > 0;
    const open = if (local) !s.side.machines.local_closed else item.group != null;
    const key = if (local) b.id("machine.local") else b.keyId(b.keyId(b.id("machine.row"), @tagName(item.mode)), if (paired) item.peer_id else item.node_id);
    const connected = local or v.network(item.mode).enabled;
    const can_request = local or paired or (v.pending() == null and !v.busy);
    const hit = try c.control(key, r, can_request);
    if (hit.hovered or hit.focused) try c.box(r, 8, c.palette.sidebar_row_hover);
    const cy = r.y + r.h / 2;
    const active = !local and v.host != null and b.same(v.host.?.peer_id, item.peer_id);
    const ink = if (active) c.palette.accent else c.palette.icon_muted;
    try c.icon(if (open) .chevron_down else .chevron_right, rect(r.x + 6, cy - 6, 12, 12), ink);
    try c.icon(.monitor, rect(r.x + 19, cy - 7.5, 15, 15), ink);
    if (item.online) try c.box(rect(r.x + 30, cy + 2, 5, 5), 2.5, c.palette.ok_text);
    const cached = if (item.group) |g| g.snapshot != null and g.failed and (!active or v.fetching or v.offline) else false;
    const detail = if (local) "" else if (!connected) s.tr("Enable", "启用") else if (!paired) s.tr("Connect", "连接") else if (cached) s.tr("Cached", "已缓存") else if (!item.control) s.tr("Read only", "只读") else "";
    const width: f32 = if (detail.len == 0) 0 else 10 + try b.textWidth(c, detail, 11.5, .regular);
    try c.labelStyled(r.inset(.{ .left = 40, .right = width + 6 }), item.name, .{ .px = 13, .weight = .medium, .color = if (active) c.palette.accent else c.palette.text_muted, .ellipsis = true });
    if (detail.len > 0) try c.label(rect(r.right() - width, r.y, width, r.h), detail, 11.5, if (!paired or !connected) c.palette.accent else c.palette.text_muted, false);
    if (!hit.clicked) return;
    if (local) {
        s.side.machines.local_closed = open;
        s.side.filter_hash = null;
        c.requestFrame();
    } else if (!connected) {
        try emit(f, .{ .enable = item.mode });
    } else if (paired) {
        try emit(f, .{ .expand = item.peer_id });
    } else {
        try emit(f, .{ .match = .{ .mode = item.mode, .device_id = item.device_id, .node_id = item.node_id } });
    }
}

pub fn note(f: *b.Frame, group: *const Group, r: b.R) !void {
    const s = f.s;
    const c = f.c;
    const retry = group.failed and group.ticket == 0;
    const text = if (group.failed or group.snapshot == null) switch (group.notice) {
        .loading => s.tr("Loading sessions…", "正在加载会话…"),
        .waiting => s.tr("Waiting for Kephal…", "等待远端 Kephal 响应…"),
        .no_reply => s.tr("No reply from Kephal", "远端 Kephal 未响应"),
        .offline => s.tr("Device unavailable", "设备连接不可用"),
        .denied => s.tr("Check pairing", "请检查配对授权"),
        .unavailable => s.tr("Couldn’t load sessions", "暂时无法加载会话"),
    } else if (s.side.running_only) s.tr("No running sessions", "没有运行中的会话") else if (s.side.search.textLen() != 0) s.tr("No matches", "没有匹配的会话") else s.tr("No projects yet", "暂无项目");
    const area = r.inset(.{ .left = 24, .right = if (retry) 58 else 4 });
    try c.labelStyled(area, text, .{ .px = 12, .color = c.palette.text_muted, .ellipsis = true });
    if (retry) {
        const key = b.keyId(b.id("machine.retry.catalog"), group.peer_id);
        const button = rect(r.right() - 54, r.y + 2, 52, r.h - 4);
        const clicked = try highlight(c, key, button, false, true);
        try c.labelWeight(button, s.tr("Retry", "重试"), 12, .medium, c.palette.accent, true);
        if (clicked) try emit(f, .{ .retry_catalog = group.peer_id });
    }
}

pub fn request(f: *b.Frame, r: b.R, p: t.Match) !void {
    const s = f.s;
    const c = f.c;
    const key = b.keyId(b.id("machine.request"), p.request_id);
    try c.box(r, 12, c.palette.surface_raised);
    const body = r.inset(.symmetric(10, 0));
    try c.labelWeight(rect(body.x, r.y + 5, body.w, 21), p.name, 13, .semibold, c.palette.text, false);
    const detail = if (p.denied) s.tr("Request declined", "对方已拒绝连接") else if (p.outgoing) s.tr("Confirm on the other computer", "请在对方电脑上确认") else s.tr("Check the code on both screens", "请核对两端的验证码");
    try c.label(rect(body.x, r.y + 26, body.w, 19), detail, 11.5, c.palette.text_muted, false);
    try c.labelStyled(rect(body.x, r.y + 45, body.w, 23), p.verification, .{ .px = 16, .mono = true, .tnum = true, .color = c.palette.accent });
    if (!p.outgoing) {
        try c.label(rect(body.x, r.y + 72, body.w, 18), s.tr("Allows reading and controlling", "允许读取和控制本机所有会话"), 11.5, c.palette.warning, false);
        try c.label(rect(body.x, r.y + 89, body.w, 18), s.tr("all current and future sessions.", "包括之后新建的会话。"), 11.5, c.palette.warning, false);
    }
    const button = rect(body.x, r.bottom() - 38, if (p.outgoing) body.w else (body.w - w.ControlMetrics.glass_gap) / 2, w.ControlMetrics.compact);
    var args = t.MatchParams{ .mode = p.mode, .device_id = p.device_id, .node_id = p.node_id, .request_id = p.request_id, .action = if (p.outgoing) .cancel else .deny };
    if ((try w.button(c, w.childId(key, 1), button, .{ .label = if (p.denied) s.tr("Dismiss", "知道了") else if (p.outgoing) s.tr("Cancel", "取消") else s.tr("Deny", "拒绝"), .disabled = s.machines.busy })).clicked)
        try emit(f, .{ .match = args });
    if (!p.outgoing and (try w.button(c, w.childId(key, 2), rect(button.right() + w.ControlMetrics.glass_gap, button.y, button.w, button.h), .{ .label = s.tr("Allow", "允许"), .variant = .primary, .disabled = s.machines.busy })).clicked) {
        args.action = .allow;
        try emit(f, .{ .match = args });
    }
}

fn connectionHint(s: *b.WorkbenchState, reason: Str) Str {
    if (b.same(reason, "SystemNotInstalled")) return s.tr("Install Tailscale or use LAN.", "请安装 Tailscale 或使用局域网");
    if (b.same(reason, "SystemNotRunning")) return s.tr("Sign in to Tailscale first.", "请先连接系统 Tailscale");
    if (b.same(reason, "login_required")) return s.tr("Sign in via connection settings.", "请在连接设置中登录");
    if (b.same(reason, "approval_required")) return s.tr("Waiting for device approval.", "等待管理员批准设备");
    if (b.same(reason, "InvitationExpired")) return s.tr("Request expired. Connect again.", "请求已过期，请重新连接");
    if (b.same(reason, "AlreadyPaired")) return s.tr("Check existing permissions.", "请检查已有的设备授权");
    if (b.same(reason, "Unpaired")) return s.tr("Pair this computer again.", "请重新配对这台机器");
    if (b.same(reason, "AddressInUse")) return s.tr("The UDP port is in use.", "UDP 端口已被占用");
    if (b.same(reason, "Busy")) return s.tr("Please try again shortly.", "请稍后重试");
    return s.tr("Check both computers and retry.", "请检查两端连接后重试");
}

fn failureReason(v: View) Str {
    const failure = b.fallback(v.failure, v.status.last_error);
    if (failure.len > 0) return failure;
    for (v.status.networks) |n| if (n.enabled and b.same(n.state, "online")) return "";
    for (v.status.networks) |n| {
        if (!n.enabled) continue;
        if (n.last_error.len > 0) return n.last_error;
        if (b.same(n.state, "login_required") or b.same(n.state, "approval_required")) return n.state;
    }
    return "";
}

pub fn requestHeight(f: *b.Frame) f32 {
    if (f.s.surface != .desktop) return 0;
    if (f.s.machines.pending() != null) return 0;
    return if (failureReason(f.s.machines).len > 0) 30 else 0;
}

pub fn scopeNotice(f: *b.Frame, r: b.R) !void {
    const v = f.s.machines;
    const c = f.c;
    if (try highlight(c, b.id("scope.network.error"), r, false, true)) {
        f.s.side.scope_open = false;
        try emit(f, .settings);
    }
    try c.label(r, connectionHint(f.s, failureReason(v)), 11.5, c.palette.warning, true);
}

pub fn scopeFooter(f: *b.Frame, r: b.R) !f32 {
    if (f.s.surface != .desktop) return 0;
    const v = f.s.machines;
    if (v.status.anyNetworkEnabled()) return 0;
    const c = f.c;
    const w_btn = r.w * 0.5;
    const btn = rect(r.right() - w_btn, r.y, w_btn, r.h);
    const hit = try w.button(c, b.id("machine.automatic"), btn, .{ .label = f.s.tr("Discover", "自动发现"), .leading = .monitor, .variant = .ghost, .disabled = v.busy or v.loading });
    if (hit.hovered) try w.tooltip(c, btn, f.s.tr("Enable discovery over LAN and system Tailscale on both computers", "两台电脑都需开启局域网和系统 Tailscale 自动发现"));
    if (hit.clicked) {
        f.s.side.scope_open = false;
        try emit(f, .automatic);
    }
    return w_btn;
}

test "project list shows only discovered Kephal devices and prefers a paired transport" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const v = View{ .status = .{
        .networks = &.{
            .{ .mode = .lan, .enabled = true, .state = "online", .peers = &.{ .{ .id = "a", .node_id = "desk", .usable = true }, .{ .id = "b", .node_id = "other", .usable = true } } },
            .{ .mode = .system, .enabled = true, .state = "online", .peers = &.{ .{ .id = "phone", .usable = true }, .{ .id = "ts", .node_id = "desk", .usable = true } } },
        },
        .peers = &.{.{ .mode = .system, .outgoing = true, .device_id = "ts", .node_id = "desk", .peer_id = "grant" }},
    } };
    const items = try choices(ar.allocator(), v);
    try std.testing.expectEqual(2, items.len);
    try std.testing.expectEqualStrings("grant", items[0].peer_id);
    try std.testing.expectEqualStrings("other", items[1].node_id);
    const offline = View{ .status = .{ .networks = v.status.networks[0..1], .peers = v.status.peers } };
    const alternate = try choices(ar.allocator(), offline);
    try std.testing.expectEqual(3, alternate.len);
    try std.testing.expectEqual(t.Mode.lan, alternate[1].mode);
}
