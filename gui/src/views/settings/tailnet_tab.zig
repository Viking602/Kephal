//! Connection preferences and the optional delivery popover.
const std = @import("std");
const w = @import("ui").widgets;
const m = @import("mod.zig");
const l = m.controls;
const t = m.protocol.Tailnet;
const Pane = l.Pane;
const Str = m.Str;
const id = m.id;
const eq = m.equal;

fn emit(p: *Pane, action: m.TailnetAction) !void {
    try p.f.emit(.{ .tailnet = action });
}

fn statusText(s: *m.SettingsState, n: t.Network) Str {
    if (!n.enabled) return s.local("Off", "未启用");
    if (eq(n.state, "online")) return s.local("Online", "在线");
    if (eq(n.state, "login_required")) return s.local("Sign in required", "等待登录");
    if (eq(n.state, "approval_required")) return s.local("Waiting for device approval", "等待设备审批");
    if (eq(n.state, "failed")) return s.local("Unavailable", "不可用");
    if (eq(n.state, "reconnecting")) return s.local("Reconnecting…", "正在重连…");
    return s.local("Connecting…", "正在连接…");
}

fn network(st: t.Status, mode: t.Mode) t.Network {
    for (st.networks) |n| if (n.mode == mode) return n;
    return .{ .mode = mode };
}

fn modeText(s: *m.SettingsState, mode: t.Mode) Str {
    return switch (mode) {
        .lan => s.local("LAN", "局域网"),
        .system => s.local("System", "系统"),
        .embedded => s.local("Independent", "独立登录"),
    };
}

fn errorText(s: *m.SettingsState, raw: Str) Str {
    if (eq(raw, "MissingBase") or eq(raw, "InvalidResponse")) return s.local("Could not verify the update. Refreshing the conversation.", "本次更新未通过校验，正在重新同步会话。");
    if (eq(raw, "CommandConflict")) return s.local("This command ID was used for a different message.", "此命令 ID 已用于另一条消息。");
    if (eq(raw, "NotFound")) return s.local("The requested conversation or item is no longer available.", "该会话或消息已不可用。");
    if (eq(raw, "DeliveryExpired")) return s.local("The automatic retry period has ended.", "自动重试时间已结束。");
    if (eq(raw, "OutboxFull")) return s.local("The outbox is full. Cancel or remove old messages, then try again.", "本机发件箱已满。请撤回或移除旧消息后重试。");
    if (eq(raw, "DeliveryChanged")) return s.local("The message status changed. Checking the latest result…", "消息状态已变化，正在更新…");
    if (eq(raw, "LocalReceiptMissing")) return s.local("No local record found. The draft is still here.", "未找到本机记录，草稿仍保留。");
    if (eq(raw, "TextTooLarge") or eq(raw, "RequestTooLarge")) return s.local("This message is too large. Split it into shorter messages.", "消息过长，请分段发送。");
    if (eq(raw, "NotConnected") or eq(raw, "Backpressure")) return s.local("Connection interrupted. Retrying automatically.", "连接中断，正在自动重试。");
    if (eq(raw, "WrongTarget")) return s.local("This invitation or response belongs to a different device.", "邀请或响应与当前设备不符。");
    if (eq(raw, "Forbidden")) return s.local("The host has not granted this permission.", "主机未授予此权限。");
    if (eq(raw, "InvitationExpired")) return s.local("This invitation has expired. Create a new one on the host.", "邀请已过期，请在主机重新创建。");
    if (eq(raw, "InvalidInvitation")) return s.local("Check the invitation code and the selected network.", "请检查邀请码和所选网络。");
    if (eq(raw, "AlreadyPaired")) return s.local("This device is already paired. Revoke its existing grant to pair again.", "设备已配对。如需重新配对，请先撤销现有授权。");
    if (eq(raw, "DeliveryUnknown")) return s.local("Delivery is uncertain. Check the receipt before sending again.", "送达状态不确定，请先查回执再决定是否重发。");
    if (eq(raw, "Offline") or eq(raw, "Timeout")) return s.local("Cannot reach the host. Check the network on both devices.", "无法连接主机，请检查两端设备的网络连接。");
    if (eq(raw, "Unpaired")) return s.local("This pairing is no longer active.", "该配对已失效。");
    if (eq(raw, "LocalIdentityChanged")) return s.local("The Tailscale identity changed. Check the account used for pairing.", "Tailscale 身份已更改，请检查配对时使用的账号。");
    if (eq(raw, "PeerUnavailable") or eq(raw, "PeerChanged") or eq(raw, "UnknownPeer")) return s.local("The paired device is unavailable. Check its network and access rules.", "配对设备不可用，请检查其网络连接和访问规则。");
    if (eq(raw, "NodeExpired")) return s.local("The device identity expired. Sign out and sign in again.", "设备身份已过期，请退出后重新登录。");
    if (eq(raw, "TailnetLockUnsupported")) return s.local("This network requires Tailnet Lock. Use the system Tailscale connection.", "此网络要求 Tailnet Lock，请使用系统 Tailscale 连接。");
    if (eq(raw, "SystemNotInstalled")) return s.local("Tailscale CLI was not found. Install Tailscale or use independent login.", "未找到 Tailscale 命令行程序，请安装 Tailscale 或使用独立登录。");
    if (eq(raw, "SystemNotRunning")) return s.local("Connect the system Tailscale client first.", "请先连接系统 Tailscale 客户端。");
    return raw;
}

fn confirmation(p: *Pane, key: u64, r: w.Rect, label: Str, enabled: bool) !bool {
    const s = p.f.s;
    const armed = s.tailnet_confirm == key;
    const pressed = if (armed)
        try l.dangerGlassButton(p.f.c, key, r, s.local("Confirm", "确认"), null, enabled)
    else
        try l.glassButton(p.f.c, key, r, label, null, enabled);
    if (pressed) {
        s.tailnet_confirm = if (armed) 0 else key;
        p.f.c.requestFrame();
        return armed;
    }
    return false;
}

fn paintNetwork(p: *Pane, n: t.Network) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const embedded = n.mode == .embedded;
    const ready = !s.data.tailnet.busy and s.data.connected;
    if (n.mode == .lan) {
        const row = try p.flatRow(s.local("LAN discovery", "局域网发现"), s.local("Show this computer on the local network. Access requires your confirmation.", "同一局域网中的设备可以发现本机，访问会话需经你确认。"), w.ControlMetrics.switch_w, 24, false);
        if (!row.intersect(p.view).isEmpty()) {
            if (try p.toggleAtEnabled(id("tn.lan"), row, n.enabled, ready)) |v|
                try emit(p, .{ .config = .{ .mode = .lan, .enabled = v } });
        }
        if (n.enabled and n.last_error.len > 0) try l.wrapNote(p, errorText(s, n.last_error), c.palette.warning);
        return p.cardDivider();
    }
    const desc = if (embedded)
        s.local("A separate Tailscale device for Kephal. You can sign in to another tailnet.", "Kephal 会注册为独立设备，可登录另一个 Tailscale 网络。")
    else
        s.local("Use the Tailscale connection on this computer. Turning this off only stops Kephal access.", "使用这台电脑的 Tailscale 连接。关闭后仅停止 Kephal 的远程访问。");
    const key = if (embedded) id("tn.embedded") else id("tn.system");
    const toggle = try p.flatRow(if (embedded) s.local("Independent login", "独立登录") else s.local("System Tailscale", "系统 Tailscale"), desc, w.ControlMetrics.switch_w, 24, false);
    if (!toggle.intersect(p.view).isEmpty()) {
        if (try p.toggleAtEnabled(key, toggle, n.enabled, ready)) |v| {
            if (embedded and v) try emit(p, .login) else try emit(p, .{ .config = .{ .mode = n.mode, .enabled = v } });
        }
    }
    if (n.enabled) {
        const address = m.fallback(n.ipv4, n.ipv6);
        const text = if (address.len > 0) try f.fmt("{s}  ·  {s}  ·  {s}  ·  UDP {d}", .{ statusText(s, n), m.fallback(n.name, n.hostname), address, n.port }) else statusText(s, n);
        try l.wrapNote(p, text, if (eq(n.state, "online")) c.palette.ok_text else c.palette.text_subtle);
        if (n.last_error.len > 0) try l.wrapNote(p, errorText(s, n.last_error), c.palette.warning);
        if (s.tailnet_advanced and n.local_id.len != 0) {
            const copy = p.row(30);
            if (try l.glassButton(c, m.keyed(key, "copy"), copy, try f.fmt("{s}   {s}", .{ s.local("Copy device ID", "复制设备 ID"), n.local_id }), .copy, true))
                try f.emit(.{ .copy_text = n.local_id });
        }
        if (embedded and n.login_url.len != 0) {
            const row = p.row(32);
            if (try l.accentButton(c, id("tn.auth"), l.column(row, 0, 2, 8), s.local("Sign in", "打开登录页"), null, ready))
                try f.emit(.{ .open_url = n.login_url });
            if (try l.glassButton(c, id("tn.link"), l.column(row, 1, 2, 8), s.local("Copy sign-in link", "复制登录链接"), .copy, ready))
                try f.emit(.{ .copy_text = n.login_url });
        }
        if (embedded and s.tailnet_advanced) {
            if (try p.toggleAtEnabled(id("tn.direct"), try p.field(s.local("Allow direct paths", "允许直连")), n.direct, ready)) |v| try emit(p, .{ .config = .{ .mode = n.mode, .enabled = true, .direct = v } });
            const signout = try p.flatRow(s.local("Sign out", "退出独立登录"), s.local("Removes this device’s independent login and pairings.", "同时清除独立节点的配对记录。"), 90, 30, false);
            if (!signout.intersect(p.view).isEmpty() and try confirmation(p, id("tn.logout"), signout, s.local("Sign out", "退出登录"), ready))
                try emit(p, .logout);
        }
        p.pad(4);
    }
    if (!embedded) try p.cardDivider();
}

fn paired(p: *Pane, v: m.TailnetView) !void {
    if (v.status.peers.len == 0) return;
    const f = p.f;
    const s = f.s;
    try p.section(s.local("Devices and permissions", "设备与权限"));
    for (v.status.peers, 0..) |peer, index| {
        const key = m.keyed(id("tn.peer"), peer.peer_id);
        const direction = if (peer.pending) s.local("Invitation pending", "等待配对") else if (peer.outgoing) s.local("Remote host", "远程主机") else s.local("Can access this computer", "可访问本机");
        const scope = if (peer.thread_id.len == 0) s.local("All conversations", "所有会话") else peer.thread_id;
        const access = if (peer.control) s.local("Control", "可控制") else s.local("Read", "可读取");
        const detail = try f.fmt("{s}  ·  {s}  ·  {s}{s}\n{s}", .{
            modeText(s, peer.mode), direction, access,
            if (peer.approve) s.local(" + approvals", " + 可审批") else "",
            scope,
        });
        const row = try p.flatRow(m.fallback(peer.name, peer.device_id), detail, if (peer.outgoing) 158 else 76, 30, index + 1 != v.status.peers.len);
        if (row.intersect(p.view).isEmpty()) continue;
        if (peer.outgoing and try l.glassButton(f.c, m.keyed(key, "open"), l.column(row, 0, 2, 6), s.local("Open", "打开"), null, !v.busy and network(v.status, peer.mode).enabled)) {
            p.scroll.offset = 0;
            try emit(p, .{ .select = .{ .peer_id = peer.peer_id, .thread_id = peer.thread_id } });
        }
        if (try confirmation(p, key, if (peer.outgoing) l.column(row, 1, 2, 6) else row, s.local("Revoke", "撤销"), !v.busy))
            try emit(p, .{ .revoke = peer.peer_id });
    }
    try p.endSection();
}

fn pairing(p: *Pane, v: m.TailnetView, n: t.Network) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    try p.section(s.local("Invite a device to this computer", "邀请设备访问本机"));
    p.pad(12);
    var labels: std.ArrayList(Str) = .empty;
    var devices: std.ArrayList(t.Device) = .empty;
    try labels.append(c.temp(), s.local("Select a device", "选择一台设备"));
    var selected: usize = 0;
    for (n.peers) |device| {
        if (!device.usable) continue;
        try devices.append(c.temp(), device);
        try labels.append(c.temp(), try f.fmt("{s}  ·  {s}", .{ m.fallback(device.name, device.id), m.fallback(device.ipv4, device.ipv6) }));
        if (m.keyed(id(n.local_id), device.id) == s.tailnet_device) selected = devices.items.len;
    }
    if (devices.items.len == 0) {
        try l.wrapNote(p, s.local("No eligible peers. Sign in on the other device and check your tailnet rules.", "没有可用设备。请在另一端登录，并检查网络访问规则。"), c.palette.text_muted);
    } else {
        if (try l.choice(f, id("tn.device"), p.row(34), labels.items, selected)) |index| {
            selected = index;
            s.tailnet_device = if (index == 0) 0 else m.keyed(id(n.local_id), devices.items[index - 1].id);
            s.tailnet_control = false;
            s.tailnet_approve = false;
            s.tailnet_scope = 0;
        }
        const all = id("tn.all");
        const current = s.data.active_thread;
        const current_key = m.keyed(id("tn.scope"), current);
        if (s.tailnet_scope == 0 and current.len != 0) s.tailnet_scope = current_key;
        const scope_labels: []const Str = &.{ s.local("Choose access", "选择范围"), s.local("Current conversation", "当前会话"), s.local("All conversations", "所有会话") };
        const which: usize = if (s.tailnet_scope == all) 2 else if (current.len > 0 and s.tailnet_scope == current_key) 1 else 0;
        if (try p.menu(id("tn.scope"), s.local("Share", "授权范围"), scope_labels, which)) |index| {
            s.tailnet_scope = if (index == 2) all else if (index == 1) current_key else 0;
        }
        if (which == 1) try l.wrapNote(p, current, c.palette.text_subtle);
        if (which == 2) try l.wrapNote(p, s.local("Includes existing and future conversations on this host.", "包含这台主机上已有的会话和之后新建的会话。"), c.palette.warning);
        if (current.len == 0 and which != 2) try l.wrapNote(p, s.local("Select a local conversation first, or explicitly share all conversations.", "请先选中本地会话，或明确授权所有会话。"), c.palette.text_subtle);
        if (try p.toggle(id("tn.control"), s.local("Send, steer and cancel runs", "发送、引导和取消运行"), s.tailnet_control)) |v2| s.tailnet_control = v2;
        if (try p.toggle(id("tn.approve"), s.local("Allow approval decisions", "允许处理审批"), s.tailnet_approve)) |v2| s.tailnet_approve = v2;
        if (s.tailnet_control or s.tailnet_approve)
            try l.wrapNote(p, s.local("This can allow actions on this computer. Only grant access to a trusted device.", "对方可能在本机执行操作，请只授权可信设备。"), c.palette.warning);
        if (try l.accentButton(c, id("tn.invite"), p.row(32), s.local("Create invitation", "生成邀请码"), null, !v.busy and selected != 0 and which != 0))
            try emit(p, .{ .invite = .{ .mode = n.mode, .device_id = devices.items[selected - 1].id, .thread_id = if (which == 1) current else "", .all_threads = which == 2, .control = s.tailnet_control, .approve = s.tailnet_approve } });
    }
    if (v.invite) |code| {
        try l.wrapNote(p, s.local("Valid for 10 minutes. Send the code privately to the selected device.", "有效期 10 分钟，请通过安全渠道私下发送给指定设备。"), c.palette.ok_text);
        if (try l.glassButton(c, id("tn.copy.invite"), p.row(32), s.local("Copy invitation", "复制邀请码"), .copy, true)) try f.emit(.{ .copy_text = code.code });
    }
    p.pad(5);
    try p.endSection();
    try p.section(s.local("Connect to another computer", "连接另一台电脑"));
    p.pad(12);
    const ed = try s.editor(id("tn.code"), "", false);
    const input = p.row(34);
    if (!input.intersect(p.view).isEmpty())
        _ = try w.textInput(c, id("tn.code"), input, ed, .{ .placeholder = s.local("Paste the host’s invitation", "粘贴主机提供的邀请码"), .password = true, .font = .{ .px = 13 } });
    const code = std.mem.trim(u8, ed.text(), " \t\r\n");
    if (try l.accentButton(c, id("tn.join"), p.row(32), s.local("Pair with host", "配对主机"), null, !v.busy and code.len != 0))
        try emit(p, .{ .pair = .{ .mode = n.mode, .code = code } });
    p.pad(5);
    try p.endSection();
}

fn connections(p: *Pane, v: m.TailnetView) !void {
    const s = p.f.s;
    try p.section(s.local("Find computers", "发现机器"));
    try paintNetwork(p, network(v.status, .lan));
    try paintNetwork(p, network(v.status, .system));
    try paintNetwork(p, network(v.status, .embedded));
    try p.endSection();
    const pending = v.status.matches.len != 0;
    if (v.status.anyNetworkEnabled() and try l.accentButton(p.f.c, id("tn.machines"), p.row(34), if (pending) s.local("Review connection requests", "查看连接请求") else s.local("Choose a computer", "选择机器"), .monitor, !v.busy))
        try emit(p, .show_machines);
    try l.wrapNote(p, s.local("Turn on auto discovery on both computers. Confirm the first connection on the host.", "在两台电脑上开启自动发现，首次连接时在目标电脑上确认。"), p.f.c.palette.text_muted);
    try paired(p, v);
    if (try l.glassButton(p.f.c, id("tn.advanced"), p.row(32), s.local("Advanced options & invitations", "高级选项与邀请码"), if (s.tailnet_advanced) .chevron_up else .chevron_down, true)) {
        s.tailnet_advanced = !s.tailnet_advanced;
        p.f.c.requestFrame();
    }
    if (!s.tailnet_advanced) return;
    var modes: std.ArrayList(t.Mode) = .empty;
    var labels: std.ArrayList(Str) = .empty;
    var selected: usize = 0;
    for (v.status.networks) |n| {
        if (!eq(n.state, "online")) continue;
        if (n.mode == s.tailnet_mode) selected = modes.items.len;
        try modes.append(p.f.c.temp(), n.mode);
        try labels.append(p.f.c.temp(), modeText(s, n.mode));
    }
    if (modes.items.len == 0) return;
    if (modes.items.len > 1) {
        if (try p.segmentAt(id("tn.mode"), p.row(32), labels.items, selected)) |idx| selected = idx;
    }
    if (s.tailnet_mode != modes.items[selected]) s.tailnet_device = 0;
    s.tailnet_mode = modes.items[selected];
    try pairing(p, v, network(v.status, s.tailnet_mode));
}

fn localFmt(f: *m.Frame, comptime en: Str, comptime zh: Str, args: anytype) !Str {
    return if (f.s.language() == .en) f.fmt(en, args) else f.fmt(zh, args);
}

fn syncHint(p: *Pane, v: m.TailnetView) !Str {
    const s = p.f.s;
    if (v.last_synced <= 0 or v.snapshot == null) {
        return if (v.sync_error.len == 0) s.local("Reading the conversation…", "正在读取会话…") else s.local("History will load on reconnect", "重连后自动读取历史");
    }
    const seconds: u64 = @intFromFloat(@max(0, p.f.c.now - v.last_synced));
    if (seconds < 5) return s.local("Synced just now", "刚刚同步");
    if (seconds < 60) return localFmt(p.f, "Synced {d}s ago", "{d} 秒前同步", .{seconds});
    if (seconds < 3600) return localFmt(p.f, "Synced {d}m ago", "{d} 分钟前同步", .{seconds / 60});
    return localFmt(p.f, "Synced {d}h ago", "{d} 小时前同步", .{seconds / 3600});
}

fn syncBar(p: *Pane, v: m.TailnetView) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    const lost = v.sync_error.len != 0;
    const waiting = v.snapshot == null or v.cached;
    const slow = v.slow(c.now);
    const recovered = !lost and !slow and v.restored_at > 0 and c.now - v.restored_at < 2;
    const row = p.spacedRow(32, 6);
    if (row.intersect(p.view).isEmpty()) return;
    if (recovered) c.scheduleRefresh(2 - (c.now - v.restored_at));
    const ink = if (lost or slow) pal.warning else if (waiting) pal.accent else pal.ok_text;
    const title = if (lost)
        (if (v.cached) s.local("Offline copy", "离线副本") else s.local("Disconnected", "连接中断"))
    else if (slow)
        s.local("Slow connection", "网络较慢")
    else if (waiting)
        (if (v.cached) s.local("Syncing", "正在同步") else s.local("Connecting", "正在连接"))
    else if (recovered)
        s.local("Reconnected", "已重新连接")
    else
        s.local("Host online", "主机在线");
    if (waiting and !lost and v.syncing) {
        try l.loadingIcon(c, .loader_circle, w.rect(row.x, row.y + 9, 14, 14), ink);
    } else {
        try c.box(w.rect(row.x + 3, row.y + 12, 8, 8), 4, ink);
    }
    const left = row.x + 20;
    const tw = (try c.text.measure(title, .{ .px = 12 * c.scale, .weight = .medium }, 0)).width / c.scale;
    const button: f32 = if (lost) (if (row.w >= 380) 92 else 34) else 0;
    try c.labelWeight(w.rect(left, row.y, tw + 2, row.h), title, 12, .medium, ink, false);
    const caption = try syncHint(p, v);
    const remaining = @max(0, v.retry_at - c.now);
    const countdown = lost and remaining > 0 and row.w > 455 and !v.syncing;
    if (countdown) c.scheduleRefresh(@min(1.0, remaining));
    const detail = if (countdown)
        try localFmt(f, "{s}  ·  Retry in {d}s", "{s}  ·  {d} 秒后重试", .{ caption, @as(u64, @intFromFloat(@ceil(remaining))) })
    else
        caption;
    try c.labelStyled(w.rect(left + tw + 10, row.y, @max(0, row.right() - left - tw - 16 - button), row.h), detail, .{ .px = 11.5, .tnum = true, .color = pal.text_muted, .ellipsis = true });
    if (lost and try l.glassButton(c, id("tn.retry"), w.rect(row.right() - button, row.y + 2, button, 28), if (button > 40) s.local("Retry", "重连") else "", .refresh_cw, !v.busy and !v.syncing))
        try emit(p, .retry);
}

fn stateLabel(s: *m.SettingsState, item: t.Delivery) Str {
    return switch (item.state) {
        .queued => if (item.uncertain) s.local("Retrying with the same ID", "将用原 ID 重试") else s.local("Saved locally", "已存本机"),
        .sending => s.local("Sending", "正在发送"),
        .confirming, .checking => s.local("Checking receipt", "核对回执"),
        .accepted => s.local("Received by host", "主机已接收"),
        .expired => s.local("Expired · not sent", "已过期，未发送"),
        .failed => s.local("Could not send", "未能发送"),
        .canceled => s.local("Canceled", "已取消"),
        .unknown => s.local("Delivery unconfirmed", "送达未确认"),
    };
}

fn outboxAction(p: *Pane, item: t.Delivery, action: @FieldType(t.OutboxParams, "action")) !void {
    try emit(p, .{ .outbox = .{
        .peer_id = item.peer_id,
        .thread_id = item.thread_id,
        .command_id = item.command_id,
        .action = action,
    } });
}

fn deliveryRow(p: *Pane, v: m.TailnetView, item: t.Delivery, blocked: bool) !void {
    const f = p.f;
    const c = f.c;
    const s = f.s;
    const pal = c.palette;
    const key = m.keyed(m.keyed(id("tn.delivery"), item.peer_id), item.command_id);
    const available = !v.outbox_busy;
    const in_flight = item.state == .sending or item.state == .checking;
    const retry = !blocked and (item.state == .queued or item.state == .confirming);
    const done = !item.pending();
    const ink = if (done) pal.danger else if (in_flight) pal.accent else pal.warning;
    const row = p.row(50);
    if (!row.intersect(p.view).isEmpty()) {
        try c.box(row, 9, if (done) pal.danger_surface else if (in_flight) pal.accent_surface else pal.warning_surface);
        const marker = w.rect(row.x + 9, row.y + 8, 13, 13);
        if (in_flight) try l.loadingIcon(c, .loader_circle, marker, ink) else try c.box(l.centered(marker, 7, 7), 3.5, ink);
        const controls: f32 = if (row.w >= 420) 78 else 60;
        var right = row.right() - 8;
        if (item.cancelable() or done) {
            right -= controls;
            const label = if (done) s.local("Dismiss", "移除") else s.local("Cancel", "撤回");
            if (try confirmation(p, m.keyed(key, "cancel"), w.rect(right, row.y + 11, controls, 28), label, available))
                try outboxAction(p, item, if (done) .dismiss else .cancel);
            right -= 6;
        }
        if (retry) {
            right -= controls;
            if (try l.glassButton(c, m.keyed(key, "retry"), w.rect(right, row.y + 11, controls, 28), if (item.state == .confirming) s.local("Check", "核对") else s.local("Retry", "重试"), null, available))
                try outboxAction(p, item, .retry);
        } else if (done) {
            right -= 36;
            if (try l.glassButton(c, m.keyed(key, "copy"), w.rect(right, row.y + 11, 36, 28), "", .copy, item.text.len > 0))
                try f.emit(.{ .copy_text = item.text });
        }
        const width = @max(1, right - row.x - 34);
        const status = if (blocked and item.state == .queued) s.local("Waiting for the previous message", "等待上一条送达") else stateLabel(s, item);
        try c.labelStyled(w.rect(row.x + 27, row.y + 4, width, 20), status, .{ .px = 12, .weight = .medium, .color = ink, .ellipsis = true });
        try c.labelStyled(w.rect(row.x + 27, row.y + 24, width, 19), clipped(item.text, 200), .{ .px = 12, .color = pal.text, .ellipsis = true });
    }
    if (done) {
        if (item.state == .unknown) {
            try l.wrapNote(p, s.local("Check the host before resending. Your original message is still here.", "请先在主机核实结果，再决定是否重发。原文仍在本机。"), pal.warning);
            if (try l.glassButton(c, m.keyed(key, "copy.id"), p.row(28), s.local("Copy command ID", "复制命令 ID"), .copy, true))
                try f.emit(.{ .copy_text = item.command_id });
        } else if (item.state == .expired) {
            try l.wrapNote(p, s.local("Automatic delivery stopped after 30 minutes. Copy the message to send it again.", "已超过 30 分钟，自动发送已停止。可复制原文重新发送。"), pal.text_muted);
        } else if (item.detail.len > 0) try l.wrapNote(p, errorText(s, item.detail), pal.text_muted);
    }
}

fn deliveryPanel(p: *Pane, v: m.TailnetView, bar: w.Rect) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    var accepted: ?t.Delivery = null;
    var pending: usize = 0;
    var total: usize = 0;
    for (v.deliveries) |item| {
        if (item.state == .accepted) {
            accepted = item;
            continue;
        }
        total += 1;
        if (item.pending()) pending += 1;
    }
    if (v.outbox_error.len != 0) try l.wrapNote(p, errorText(s, v.outbox_error), c.palette.warning);
    const confirmed = total == 0 and accepted != null;
    if (!bar.intersect(p.view).isEmpty()) {
        const center = w.rect(bar.x, bar.y + (bar.h - 14) / 2, 14, 14);
        const ink = if (v.saving) c.palette.accent else if (confirmed) c.palette.ok_text else c.palette.text_muted;
        const label = if (v.saving)
            s.local("Saving on this device…", "正在保存到本机…")
        else if (pending > 0)
            try localFmt(f, "{d} pending  ·  Auto-retry for up to 30 min", "{d} 条待送达  ·  最多自动重试 30 分钟", .{pending})
        else if (total > 0)
            s.local("Needs attention", "需要处理")
        else if (confirmed)
            s.local("Last message received by host", "上一条消息已由主机接收")
        else if (v.cached or v.sync_error.len > 0)
            s.local("Auto-retry for up to 30 min", "断线后最多自动重试 30 分钟")
        else
            s.local("Saved on this device until confirmed", "主机确认前，消息保存在本机");
        const marker = v.saving or confirmed or total != 0;
        if (v.saving) try l.loadingIcon(c, .loader_circle, center, ink) else if (confirmed) try c.icon(.check, center, ink) else if (total != 0) try c.box(l.centered(center, 6, 6), 3, ink);
        try c.labelStyled(bar.inset(.{ .left = if (marker) 20 else 1 }), label, .{ .px = 11.5, .tnum = true, .color = ink, .ellipsis = true });
    }
    if (total == 0) return;
    var shown: usize = 0;
    var blocked = false;
    for (v.deliveries) |item| {
        if (item.state == .accepted) continue;
        if (shown == 2 and !s.tailnet_expand_queue) break;
        try deliveryRow(p, v, item, blocked);
        if (item.pending()) blocked = true;
        shown += 1;
    }
    if (total > 2 and try l.glassButton(c, id("tn.all.deliveries"), p.row(28), if (s.tailnet_expand_queue)
        s.local("Show less", "收起")
    else
        try localFmt(f, "Show all {d}", "查看全部 {d} 条", .{total}), null, true))
    {
        s.tailnet_expand_queue = !s.tailnet_expand_queue;
        c.requestFrame();
    }
}

fn receiptPanel(p: *Pane, v: m.TailnetView) !bool {
    if (v.command_id.len == 0) return false;
    const s = p.f.s;
    if (v.receipt) |receipt| {
        if (eq(receipt.state, "accepted") or eq(receipt.state, "applied")) {
            try l.wrapNote(p, if (eq(receipt.state, "accepted")) s.local("Queued on the host", "主机已入队") else s.local("Applied on the host", "主机已处理"), p.f.c.palette.ok_text);
            return false;
        }
        if (eq(receipt.state, "rejected")) {
            try l.wrapNote(p, m.fallback(receipt.detail, s.local("Rejected by the host", "主机已拒绝")), p.f.c.palette.danger);
            return false;
        }
    }
    if (v.busy) {
        try l.wrapNote(p, if (v.verifying_local) s.local("Checking the local outbox…", "正在核对本机发件箱…") else s.local("Checking with the host…", "正在向主机核对结果…"), p.f.c.palette.text_subtle);
    } else {
        try l.wrapNote(p, s.local("Delivery is unconfirmed. Check the receipt before sending again.", "未确认送达。请查询回执，避免重复发送。"), p.f.c.palette.warning);
        const row = p.row(32);
        if (try l.glassButton(p.f.c, id("tn.receipt"), l.column(row, 0, 2, 8), s.local("Check receipt", "查询回执"), null, true))
            try emit(p, .receipt);
        if (try confirmation(p, id("tn.dismiss"), l.column(row, 1, 2, 8), s.local("Dismiss", "忽略"), true))
            try emit(p, .dismiss);
        if (try l.glassButton(p.f.c, id("tn.copy.command"), p.row(28), s.local("Copy command ID", "复制命令 ID"), .copy, true))
            try p.f.emit(.{ .copy_text = v.command_id });
    }
    return true;
}

fn clipped(text: Str, limit: usize) Str {
    var i = @min(text.len, limit);
    while (i != 0 and i < text.len and (text[i] & 0xc0) == 0x80) i -= 1;
    return text[0..i];
}

fn deliveryContent(c: *w.UiContext, r: w.Rect) !void {
    const f = m.Frame.get(c);
    const s = f.s;
    const v = s.data.tailnet;
    var p = try Pane.begin(f, r.inset(.all(10)), r.w - 24, id("tn.delivery.list"), &s.remote_controls);
    defer p.restore();
    try syncBar(&p, v);
    if (v.error_name.len != 0) try l.wrapNote(&p, errorText(s, v.error_name), c.palette.warning);
    _ = try receiptPanel(&p, v);
    try deliveryPanel(&p, v, p.row(26));
    try p.finish();
}

pub fn paintDeliveryPopover(c: *w.UiContext, s: *m.SettingsState, anchor: w.Rect, open: *bool) ![]const m.SettingsAction {
    var frame = m.Frame{ .s = s, .c = c };
    const caller = c.user_data;
    c.user_data = &frame;
    defer c.user_data = caller;
    const v = s.data.tailnet;
    const height: f32 = if (v.deliveries.len != 0 or v.command_id.len != 0) 268 else if (v.error_name.len != 0 or v.sync_error.len != 0) 140 else 92;
    _ = try w.popover(c, id("tn.delivery.pop"), anchor, .{ .w = 428, .h = height, .align_end = true }, open, deliveryContent);
    return frame.actions.items;
}

/// Returns false when the existing Relay controls should paint below the tabs.
pub fn paint(p: *Pane, relay_enabled: bool) !bool {
    const s = p.f.s;
    const v = s.data.tailnet;
    const default: usize = if (relay_enabled) 1 else 0;
    const options: []const Str = &.{ s.local("Computers", "机器"), s.local("Relay", "中继") };
    if (try p.segmentAt(id("tn.tabs"), p.row(34), options, s.remote_page orelse default)) |page| {
        s.remote_page = page;
        p.scroll.offset = 0;
        s.tailnet_confirm = 0;
        s.menu = null;
        p.f.c.requestFrame();
    }
    p.pad(6);
    const page = s.remote_page orelse default;
    if (page == 1) return false;
    const failure = m.fallback(v.error_name, v.status.last_error);
    if (failure.len > 0) try l.banner(p, errorText(s, failure), .warning);
    try connections(p, v);
    return true;
}
