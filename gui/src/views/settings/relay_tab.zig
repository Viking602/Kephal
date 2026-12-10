const std = @import("std");
const ui = @import("ui");
const rich = @import("rich");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const compactEdit = @import("tabs_general.zig").compactEdit;
const pcol = m.protocol;
const Pane = l.Pane;
const rect = w.rect;
const id = m.id;
const alpha = ui.theme.withAlpha;

fn pillWidth(c: *w.UiContext, text: m.Str, px: f32) !f32 {
    const measured = try c.text.measure(text, .{ .px = px * c.scale, .weight = .medium }, 0);
    return @max(42, @ceil(measured.width / c.scale) + 16);
}

fn statusPill(c: *w.UiContext, r: w.Rect, text: m.Str, tone: w.Tone, px: f32) !void {
    const pal = c.palette;
    const colors: struct { fg: w.Color, bg: w.Color, rim: w.Color } = switch (tone) {
        .success => .{ .fg = pal.success, .bg = pal.success_surface, .rim = alpha(pal.success, 0.28) },
        .warning => .{ .fg = pal.warning, .bg = pal.warning_surface, .rim = alpha(pal.warning, 0.30) },
        .danger => .{ .fg = pal.danger, .bg = pal.danger_surface, .rim = alpha(pal.danger, 0.30) },
        .accent => .{ .fg = pal.accent, .bg = pal.accent_surface, .rim = alpha(pal.accent, 0.28) },
        else => .{ .fg = pal.text_muted, .bg = alpha(pal.text_subtle, if (pal.dark) 0.16 else 0.10), .rim = pal.border_subtle },
    };
    try c.border(r, r.h / 2, colors.bg, colors.rim, 1 / c.scale);
    try c.labelWeight(r, text, px, .medium, colors.fg, true);
}

fn relayStatusLabel(s: *const m.SettingsState, raw: m.Str) m.Str {
    if (std.ascii.eqlIgnoreCase(raw, "connected") or std.ascii.eqlIgnoreCase(raw, "online"))
        return s.local("Connected", "已连接");
    if (std.ascii.eqlIgnoreCase(raw, "connecting") or std.ascii.eqlIgnoreCase(raw, "reconnecting"))
        return s.local("Connecting…", "连接中…");
    if (raw.len == 0 or std.ascii.eqlIgnoreCase(raw, "disconnected") or std.ascii.eqlIgnoreCase(raw, "offline"))
        return s.local("Disconnected", "未连接");
    return raw;
}

fn decodeQrTexture(s: *m.SettingsState, c: *w.UiContext, b64: m.Str) ?ui.scene.Rect {
    if (b64.len == 0) return null;
    const h = m.id(b64);
    const engine_addr = @intFromPtr(&c.text);
    if (s.qr_cache_hash == h and s.qr_cache_engine == engine_addr) return s.qr_cache_uv;
    s.qr_cache_hash = h;
    s.qr_cache_engine = engine_addr;
    s.qr_cache_uv = null;

    // Strip optional data URI prefix
    const payload = if (std.mem.indexOf(u8, b64, ",")) |comma| b64[comma + 1 ..] else b64;
    const dec = std.base64.standard.Decoder;
    const decoded_len = dec.calcSizeForSlice(payload) catch return null;
    if (decoded_len == 0 or decoded_len > 2 * 1024 * 1024) return null;
    const png_bytes = c.temp().alloc(u8, decoded_len) catch return null;
    dec.decode(png_bytes, payload) catch return null;
    var img = rich.image_decode.decode(c.a, png_bytes) catch return null;
    defer img.deinit(c.a);
    if (img.width == 0 or img.height == 0 or img.width > 1024 or img.height > 1024) return null;
    const uv = c.text.cacheColorRect(@intCast(img.width), @intCast(img.height), img.pixels) catch return null;
    s.qr_cache_uv = uv;
    return uv;
}

pub fn paint(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const status = s.data.relay orelse pcol.RelayStatus{ .config = s.data.settings.relay };
    const cfg = status.config;

    // 1. Host Mode Configuration
    try p.section(s.local("Host PC (Accept remote connections)", "本机作为主机（接受远程连接）"));
    const connected = std.ascii.eqlIgnoreCase(status.status, "connected") or std.ascii.eqlIgnoreCase(status.status, "online");
    const connecting = std.ascii.eqlIgnoreCase(status.status, "connecting") or std.ascii.eqlIgnoreCase(status.status, "reconnecting");
    const badge_tone: w.Tone = if (connected) .success else if (connecting) .accent else .neutral;
    const status_lbl = relayStatusLabel(s, status.status);
    const status_desc = s.local("Publish this Kephal daemon over an outbound E2EE WebSocket tunnel.", "通过出站端到端加密 WebSocket 隧道开放访问。");
    const en_val = s.relay_enabled_override orelse cfg.enabled;
    const status_pw = try pillWidth(c, status_lbl, 11);
    const en_r = try p.flatRow(s.local("Enable relay host", "启用中继主机"), status_desc, status_pw + 10 + 44, 28, true);
    if (!en_r.intersect(p.view).isEmpty()) {
        try statusPill(c, rect(en_r.right() - 44 - 10 - status_pw, en_r.y + 3, status_pw, 22), status_lbl, badge_tone, 11);
        if (try p.toggleAt(id("relay.enabled"), en_r, en_val)) |v| {
            s.relay_enabled_override = v;
            c.requestFrame();
        }
    }

    if (status.host_fingerprint.len > 0) {
        const fingerprint = p.spacedRow(22, 6);
        try c.icon(.shield_check, rect(fingerprint.x, fingerprint.y + 4.5, 13, 13), c.palette.text_subtle);
        try c.labelStyled(fingerprint.inset(.{ .left = 19 }), status.host_fingerprint[0..@min(8, status.host_fingerprint.len)], .{ .px = 11, .mono = true, .color = c.palette.text_muted });
    }
    const url_ed = try compactEdit(p, id("relay.url"), s.local("Relay server URL", "中继服务器地址"), cfg.relay_url, "wss://relay.kephal.dev");
    const host_ed = try compactEdit(p, id("relay.host_name"), s.local("Host display name", "主机显示名称"), m.fallback(cfg.host_name, status.host_name), s.local("My workstation", "我的工作站"));
    const key_ed = try compactEdit(p, id("relay.reg_key"), s.local("Registration key (optional)", "注册密钥（可选）"), cfg.registration_key, s.local("Optional server key", "可选服务器密钥"));
    if (status.last_error.len > 0) try l.banner(p, status.last_error, .danger);

    const save_r = p.row(30);
    if (!save_r.intersect(p.view).isEmpty()) {
        const has_url = std.mem.trim(u8, url_ed.text(), " \t").len > 0;
        const save_lbl = if (has_url) s.local("Save & Connect", "保存并连接") else s.local("Save settings", "保存配置");
        const save_icon: w.IconId = if (has_url) .wifi else .save;
        const sw = @min(save_r.w, try l.buttonWidth(c, save_lbl, save_icon));
        const disc_lbl = s.local("Disconnect", "断开连接");
        const disc_w = @min(save_r.w * 0.45, try l.buttonWidth(c, disc_lbl, .wifi_off));
        if (connected and try l.glassButton(c, id("relay.disconnect"), rect(save_r.x, save_r.y + 1, disc_w, 28), disc_lbl, .wifi_off, true)) {
            var disabled = cfg;
            disabled.enabled = false;
            s.relay_enabled_override = false;
            try f.emit(.{ .relay_save_config = disabled });
        }
        if (try l.accentButton(c, id("relay.save"), rect(save_r.right() - sw, save_r.y + 1, sw, 28), save_lbl, save_icon, true)) {
            const next_cfg = pcol.RelayConfig{
                .enabled = s.relay_enabled_override orelse cfg.enabled,
                .relay_url = std.mem.trim(u8, url_ed.text(), " \t"),
                .host_name = std.mem.trim(u8, host_ed.text(), " \t"),
                .registration_key = std.mem.trim(u8, key_ed.text(), " \t"),
            };
            try f.emit(.{ .relay_save_config = next_cfg });
        }
    }

    // 2. Pairing & Invite Card

    const pairing = status.pairing;
    const act_r = p.row(30);
    if (!act_r.intersect(p.view).isEmpty()) {
        const pair_lbl = s.tr(.pair_device);
        const inv_lbl = s.local("Direct QR invite", "直连二维码");
        const cancel_lbl = s.local("Cancel pairing", "取消配对");
        if (pairing.active) {
            const pw = @min(act_r.w * 0.34, try l.buttonWidth(c, pair_lbl, .radio));
            const iw = @min(act_r.w * 0.34, try l.buttonWidth(c, inv_lbl, .link));
            const cw = @min(act_r.w - pw - iw - 16, try l.buttonWidth(c, cancel_lbl, .x));
            if (try l.glassButton(c, id("relay.invite"), rect(act_r.x, act_r.y + 1, iw, 28), inv_lbl, .link, true))
                try f.emit(.relay_invite_create);
            if (try l.glassButton(c, id("relay.pair"), rect(act_r.x + iw + 8, act_r.y + 1, pw, 28), pair_lbl, .radio, true))
                try f.emit(.relay_pair_start);
            if (cw > 36 and try l.dangerGlassButton(c, id("relay.pair.cancel"), rect(act_r.right() - cw, act_r.y + 1, cw, 28), cancel_lbl, .x, true))
                try f.emit(.relay_pair_cancel);
        } else {
            const pw = @min(act_r.w * 0.52, try l.buttonWidth(c, pair_lbl, .radio));
            const iw = @min(act_r.w - pw - 8, try l.buttonWidth(c, inv_lbl, .link));
            if (try l.accentButton(c, id("relay.pair"), rect(act_r.x, act_r.y + 1, pw, 28), pair_lbl, .radio, true))
                try f.emit(.relay_pair_start);
            if (iw > 36 and try l.glassButton(c, id("relay.invite"), rect(act_r.x + pw + 8, act_r.y + 1, iw, 28), inv_lbl, .link, true))
                try f.emit(.relay_invite_create);
        }
    }
    if (pairing.@"error".len > 0) try l.banner(p, pairing.@"error", .danger);
    if (pairing.active) {
        const compact = c.viewport.w < 840;
        const qr = decodeQrTexture(s, c, pairing.qr_png_base64);
        const qr_box = p.row(if (qr == null) 128 else if (compact) 318 else 176);
        if (!qr_box.intersect(p.view).isEmpty()) {
            var meta = qr_box;
            if (qr) |uv| {
                const frame = rect(qr_box.x, qr_box.y, 176, 176);
                try c.border(frame, 12, ui.theme.hex(0xffffff), c.palette.border, 1 / c.scale);
                try c.scene.glyph(c.pixels(frame.inset(.all(8))), uv, @splat(1), true);
                meta = if (compact) rect(qr_box.x, frame.bottom() + 14, qr_box.w, 128) else rect(frame.right() + 18, qr_box.y, @max(1, qr_box.right() - frame.right() - 18), 176);
            }
            const copy_lbl = s.local("Copy", "复制");
            const copy_w = @max(68, try l.buttonWidth(c, copy_lbl, .copy));
            try c.labelWeight(rect(meta.x, meta.y, meta.w, 20), s.local("Active pairing session", "配对会话进行中"), 13.5, .semibold, c.palette.text, false);
            if (pairing.pairing_code.len > 0) {
                const code_r = rect(meta.x, meta.y + 26, @min(@max(60, meta.w - copy_w - 8), 176), 28);
                try c.border(code_r, 7, c.palette.code_bg, c.palette.border, 1 / c.scale);
                try c.labelStyled(code_r, pairing.pairing_code, .{ .px = 22, .weight = .bold, .mono = true, .align_x = .center, .color = c.palette.accent });
                if (try l.glassButton(c, id("relay.copy.code"), rect(code_r.right() + 6, meta.y + 26, copy_w, 28), copy_lbl, .copy, true))
                    try l.copyText(f, pairing.pairing_code);
            }
            if (pairing.qr_uri.len > 0) {
                const uri_lbl = s.local("URI", "复制链接");
                const uri_w = @min(meta.w * 0.45, try l.buttonWidth(c, uri_lbl, .copy));
                try c.labelStyled(rect(meta.x, meta.y + 62, @max(40, meta.w - uri_w - 8), 22), pairing.qr_uri, .{ .px = 11, .mono = true, .color = c.palette.text_muted });
                if (try l.glassButton(c, id("relay.copy.uri"), rect(meta.right() - uri_w, meta.y + 60, uri_w, 26), uri_lbl, .copy, true))
                    try l.copyText(f, pairing.qr_uri);
            }
            if (pairing.last_paired_sas.len > 0) {
                const sas_r = rect(meta.x, meta.y + 92, meta.w, 24);
                try c.label(rect(sas_r.x, sas_r.y, @max(40, sas_r.w - copy_w - 8), 24), try f.fmt("SAS: {s}", .{pairing.last_paired_sas}), 12, c.palette.success, false);
                if (try l.glassButton(c, id("relay.copy.sas"), rect(sas_r.right() - copy_w, sas_r.y, copy_w, 24), copy_lbl, .copy, true))
                    try l.copyText(f, pairing.last_paired_sas);
            } else if (pairing.expires_at.len > 0) {
                try c.label(rect(meta.x, meta.y + 94, meta.w, 20), try f.fmt("{s}: {s}", .{ s.local("Expires", "过期时间"), pairing.expires_at }), 11.5, c.palette.text_subtle, false);
            }
        }
    }

    // 3. Paired Devices (Peers)
    const peers = status.peers orelse &.{};
    if (peers.len > 0) {
        try p.section(try f.fmt("{s} ({d})", .{ s.local("Paired devices", "已配对设备"), peers.len }));
    } else {
        try p.section(s.local("Paired devices", "已配对设备"));
        try p.note(s.local("No paired devices yet. Pair a device to connect your phone or another PC.", "暂无已配对设备。生成配对码即可连接手机或其他电脑。"));
    }
    const revoke_lbl = s.local("Revoke", "撤销");
    const revoke_w = try l.buttonWidth(c, revoke_lbl, .x);
    for (peers, 0..) |peer, pi| {
        const peer_desc = if (peer.sas.len > 0)
            try f.fmt("{s} · SAS {s}", .{ if (peer.online) s.tr(.connected) else s.local("Offline", "离线"), peer.sas })
        else if (peer.online)
            s.tr(.connected)
        else
            s.local("Offline", "离线");
        const state_lbl = if (peer.online) s.local("Online", "在线") else s.local("Offline", "离线");
        const state_pw = try pillWidth(c, state_lbl, 10.5);
        const pr = try p.flatRow(m.fallback(peer.label, peer.peer_id), peer_desc, state_pw + 8 + revoke_w, 28, pi + 1 < peers.len);
        if (!pr.intersect(p.view).isEmpty()) {
            try statusPill(c, rect(pr.x, pr.y + 4, state_pw, 20), state_lbl, if (peer.online) .success else .neutral, 10.5);
            if (try l.dangerGlassButton(c, m.keyed(id("peer.revoke"), peer.peer_id), rect(pr.right() - revoke_w, pr.y, revoke_w, 28), revoke_lbl, .x, true))
                try f.emit(.{ .relay_peer_revoke = peer.peer_id });
        }
    }

    // 4. Peer PC Client Mode (Connect to another Kephal host)
    const client = status.client;
    try p.section(s.local("Client mode (Connect to a remote host)", "连接远程主机（客户端模式）"));
    if (client.@"error".len > 0) try l.banner(p, client.@"error", .danger);
    const ping_lbl = s.local("Ping", "测速");
    const ping_w = try l.buttonWidth(c, ping_lbl, .activity);
    if (client.connected) {
        const disc_lbl = s.local("Disconnect", "断开连接");
        const disc_w = try l.buttonWidth(c, disc_lbl, .wifi_off);
        const conn_lbl = s.local("Connected", "已连接");
        const conn_pw = try pillWidth(c, conn_lbl, 10.5);
        const cdesc = try f.fmt("{s}{s}", .{
            m.fallback(client.relay_url, ""),
            if (client.rtt_ms > 0) try f.fmt(" · RTT {d} ms", .{client.rtt_ms}) else "",
        });
        const cr = try p.flatRow(m.fallback(client.host_name, client.host_id), cdesc, conn_pw + 8 + ping_w + 6 + disc_w, 28, true);
        if (!cr.intersect(p.view).isEmpty()) {
            try statusPill(c, rect(cr.x, cr.y + 4, conn_pw, 20), conn_lbl, .success, 10.5);
            if (try l.glassButton(c, id("relay.client.ping"), rect(cr.x + conn_pw + 8, cr.y, ping_w, 28), ping_lbl, .activity, true))
                try f.emit(.relay_client_ping);
            if (try l.dangerGlassButton(c, id("relay.client.disconnect"), rect(cr.right() - disc_w, cr.y, disc_w, 28), disc_lbl, .wifi_off, true))
                try f.emit(.relay_client_disconnect);
        }
    }

    // Saved hosts list
    const saved_hosts = client.saved_hosts orelse &.{};
    if (saved_hosts.len == 0) {
        try p.note(s.local("No saved remote hosts yet.", "暂无已保存的远程主机。"));
    } else {
        const conn_lbl = s.local("Connect", "连接");
        const rem_lbl = s.local("Remove", "移除");
        const conn_w = try l.buttonWidth(c, conn_lbl, .wifi);
        const rem_w = try l.buttonWidth(c, rem_lbl, .trash);
        for (saved_hosts, 0..) |host, hi| {
            const is_cur = client.connected and m.equal(client.host_id, host.id);
            const hdesc = if (is_cur and client.rtt_ms > 0)
                try f.fmt("{s} · {s} ({d} ms)", .{ host.relay_url, s.tr(.connected), client.rtt_ms })
            else
                m.fallback(host.relay_url, host.peer_id);
            const left_w = if (is_cur) ping_w else conn_w;
            const hr = try p.flatRow(m.fallback(host.host_name, host.id), hdesc, left_w + 6 + rem_w, 28, hi + 1 < saved_hosts.len);
            if (hr.intersect(p.view).isEmpty()) continue;
            if (is_cur) {
                if (try l.glassButton(c, m.keyed(id("relay.host.ping"), host.id), rect(hr.x, hr.y, ping_w, 28), ping_lbl, .activity, true))
                    try f.emit(.relay_client_ping);
            } else {
                if (try l.glassButton(c, m.keyed(id("relay.host.connect"), host.id), rect(hr.x, hr.y, conn_w, 28), conn_lbl, .wifi, true))
                    try f.emit(.{ .relay_client_connect = host.id });
            }
            if (try l.dangerGlassButton(c, m.keyed(id("relay.host.remove"), host.id), rect(hr.right() - rem_w, hr.y, rem_w, 28), rem_lbl, .trash, true))
                try f.emit(.{ .relay_client_remove = host.id });
        }
    }

    // 5. Pair with a remote host card
    try p.section(s.local("Pair with a remote host", "配对远程主机"));
    if (try p.segmentAt(id("relay.client.mode"), p.row(30), &.{ s.local("QR URI", "二维码链接"), s.local("Short code", "短码配对") }, s.relay_client_pair_mode)) |mode| {
        s.relay_client_pair_mode = mode;
        c.requestFrame();
    }
    const label_ed = try compactEdit(p, id("relay.client.label"), s.local("Device label", "设备备注名"), "", s.local("Work Laptop", "办公笔记本"));
    const pair_cta_lbl = s.local("Pair & Connect", "配对并连接");
    const pair_cta_w = try l.buttonWidth(c, pair_cta_lbl, .link);
    if (s.relay_client_pair_mode == 0) {
        const uri_ed = try compactEdit(p, id("relay.client.uri"), s.local("QR / Invite URI", "配对链接"), "", "kephal-relay://…");
        const pr = p.row(30);
        const trimmed = std.mem.trim(u8, uri_ed.text(), " \t");
        if (!pr.intersect(p.view).isEmpty() and try l.accentButton(c, id("relay.client.pair"), rect(pr.right() - @min(pr.w, pair_cta_w), pr.y + 1, @min(pr.w, pair_cta_w), 28), pair_cta_lbl, .link, trimmed.len > 0)) {
            try f.emit(.{ .relay_client_pair = .{ .qr_uri = trimmed, .label = std.mem.trim(u8, label_ed.text(), " \t") } });
        }
    } else {
        const curl_ed = try compactEdit(p, id("relay.client.url"), s.local("Relay URL", "中继地址"), cfg.relay_url, "wss://relay.kephal.dev");
        const code_ed = try compactEdit(p, id("relay.client.code"), s.local("Pairing code", "配对短码"), "", "ABCD-1234");
        const pr = p.row(30);
        const trimmed = std.mem.trim(u8, code_ed.text(), " \t");
        if (!pr.intersect(p.view).isEmpty() and try l.accentButton(c, id("relay.client.pair"), rect(pr.right() - @min(pr.w, pair_cta_w), pr.y + 1, @min(pr.w, pair_cta_w), 28), pair_cta_lbl, .link, trimmed.len > 0)) {
            try f.emit(.{ .relay_client_pair = .{
                .relay_url = std.mem.trim(u8, curl_ed.text(), " \t"),
                .pairing_code = trimmed,
                .label = std.mem.trim(u8, label_ed.text(), " \t"),
            } });
        }
    }
}
