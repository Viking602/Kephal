const std = @import("std");
const ui = @import("ui");
const rich = @import("rich");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const pcol = m.protocol;
const Pane = l.Pane;
const rect = w.rect;
const id = m.id;
const alpha = ui.theme.withAlpha;

fn pillWidth(c: *w.UiContext, text: m.Str, px: f32) !f32 {
    const measured = try c.text.measure(text, .{ .px = px * c.scale, .weight = w.numericWeight(580) }, 0);
    return @max(42, @ceil(measured.width / c.scale) + 16);
}

fn statusPill(c: *w.UiContext, r: w.Rect, text: m.Str, tone: w.Tone, px: f32) !void {
    const pal = c.palette;
    const colors: struct { fg: w.Color, bg: w.Color, rim: w.Color } = switch (tone) {
        .success => .{ .fg = pal.ok_text, .bg = alpha(pal.ok_text, 0.12), .rim = alpha(pal.ok_text, 0.28) },
        .warning => .{ .fg = pal.warning, .bg = alpha(pal.warning, 0.12), .rim = alpha(pal.warning, 0.28) },
        .danger => .{ .fg = pal.danger, .bg = alpha(pal.danger, 0.12), .rim = alpha(pal.danger, 0.28) },
        .accent => .{ .fg = pal.accent, .bg = alpha(pal.accent, 0.12), .rim = alpha(pal.accent, 0.28) },
        else => .{ .fg = pal.text_subtle, .bg = alpha(pal.text_subtle, if (pal.dark) 0.16 else 0.10), .rim = alpha(pal.text_subtle, 0.25) },
    };
    try c.border(r, r.h / 2, colors.bg, colors.rim, 1 / c.scale);
    try c.labelWeight(r, text, px, w.numericWeight(580), colors.fg, true);
}

fn segmentWidth(c: *w.UiContext, labels: []const m.Str) !f32 {
    var max_tab: f32 = 54;
    for (labels) |lbl| {
        const measured = try c.text.measure(lbl, .{ .px = 12 * c.scale, .weight = w.numericWeight(540) }, 0);
        max_tab = @max(max_tab, @ceil(measured.width / c.scale) + 22);
    }
    return max_tab * l.num(labels.len) + 6;
}

fn relayStatusLabel(f: *m.Frame, raw: m.Str, connected_count: i64) !m.Str {
    const s = f.s;
    if (std.ascii.eqlIgnoreCase(raw, "connected") or std.ascii.eqlIgnoreCase(raw, "online")) {
        if (connected_count > 0) {
            return if (s.language() == .en)
                try f.fmt("{d} connected", .{connected_count})
            else
                try f.fmt("{d} 台已连接", .{connected_count});
        }
        return s.local("Connected", "已连接");
    }
    if (std.ascii.eqlIgnoreCase(raw, "connecting") or std.ascii.eqlIgnoreCase(raw, "reconnecting"))
        return s.local("Connecting…", "连接中…");
    if (raw.len == 0 or std.ascii.eqlIgnoreCase(raw, "disconnected") or std.ascii.eqlIgnoreCase(raw, "offline") or std.ascii.eqlIgnoreCase(raw, "stopped") or std.ascii.eqlIgnoreCase(raw, "disabled") or std.ascii.eqlIgnoreCase(raw, "idle"))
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

fn paintPasswordField(
    c: *w.UiContext,
    input_id: u64,
    toggle_id: u64,
    r: w.Rect,
    ed: *m.Editor,
    placeholder: m.Str,
    visible: *bool,
) !void {
    _ = try w.textInput(c, input_id, r, ed, .{
        .placeholder = placeholder,
        .font = .{ .px = 13 },
        .password = !visible.*,
        .trailing_inset = 26,
    });
    const eye_r = rect(r.right() - 26, r.y + (r.h - 20) / 2, 20, 20);
    const eye_hit = try c.control(toggle_id, eye_r, true);
    if (visible.*) {
        try c.box(eye_r, 6, alpha(c.palette.accent, if (c.palette.dark) 0.18 else 0.12));
    }
    _ = try l.hoverGlassTween(c, w.childId(toggle_id, 777), eye_r, 6, !visible.* and eye_hit.hovered and c.pressed == null);
    try c.icon(
        .eye,
        rect(eye_r.x + 3.5, eye_r.y + 3.5, 13, 13),
        if (visible.*) c.palette.accent else c.palette.icon_muted,
    );
    if (eye_hit.clicked) {
        visible.* = !visible.*;
        c.requestFrame();
    }
}

pub fn paint(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const status = s.data.relay orelse pcol.RelayStatus{ .config = s.data.settings.relay };
    const cfg = status.config;
    if (try @import("tailnet_tab.zig").paint(p, cfg.enabled)) return;

    // Bind host config editors up front so the Row 1 toggle switch and Save buttons share the latest drafts.
    const url_ed = try s.editor(id("relay.url"), cfg.relay_url, false);
    const host_ed = try s.editor(id("relay.host_name"), m.fallback(cfg.host_name, status.host_name), false);
    const key_ed = try s.editor(id("relay.reg_key"), cfg.registration_key, false);

    // ── Section 1: Host PC (Accept remote connections) ───────────────────────
    try p.section(s.local("Host PC (Accept remote connections)", "本机作为主机（接受远程连接）"));
    const connected = std.ascii.eqlIgnoreCase(status.status, "connected") or std.ascii.eqlIgnoreCase(status.status, "online");
    const connecting = std.ascii.eqlIgnoreCase(status.status, "connecting") or std.ascii.eqlIgnoreCase(status.status, "reconnecting");
    const badge_tone: w.Tone = if (connected) .success else if (connecting) .accent else .neutral;
    const status_lbl = try relayStatusLabel(f, status.status, status.connected_count);
    const status_desc = s.local(
        "Publish this Kephal daemon over an outbound E2EE WebSocket tunnel. No account or public IP required.",
        "通过出站端到端加密 WebSocket 隧道对外提供访问，无需账号或公网 IP。",
    );
    const en_val = s.relay_enabled_override orelse cfg.enabled;
    const status_pw = try pillWidth(c, status_lbl, 11);
    const sw_w = w.ControlMetrics.switch_w;
    const sw_gap = w.ControlMetrics.switch_gap;
    const en_r = try p.flatRow(
        s.local("Enable Relay Host", "启用中继主机"),
        status_desc,
        status_pw + sw_gap + sw_w,
        24,
        true,
    );
    if (!en_r.intersect(p.view).isEmpty()) {
        try statusPill(c, rect(en_r.right() - sw_w - sw_gap - status_pw, en_r.y + (en_r.h - 22) / 2, status_pw, 22), status_lbl, badge_tone, 11);
        if (try p.toggleAt(id("relay.enabled"), en_r, en_val)) |v| {
            s.relay_enabled_override = v;
            try f.emit(.{ .relay_save_config = .{
                .enabled = v,
                .relay_url = std.mem.trim(u8, url_ed.text(), " \t"),
                .host_name = std.mem.trim(u8, host_ed.text(), " \t"),
                .registration_key = std.mem.trim(u8, key_ed.text(), " \t"),
            } });
        }
    }

    // Stacked host configuration block (Padding 13/16, Gap 11, no internal dividers)
    p.pad(13);

    // Field 1: Relay server URL (full width)
    const url_lbl_r = p.spacedRow(17, 4);
    if (!url_lbl_r.intersect(p.view).isEmpty()) {
        try c.labelWeight(url_lbl_r, s.local("Relay server URL", "中继服务器地址"), 12.5, w.numericWeight(560), c.palette.text, false);
    }
    const url_hint = s.local(
        "Cloudflare Workers or self-hosted kephal-relay URL (leave blank until deployed).",
        "填入自部署的 Cloudflare Workers 或 Node/Docker kephal-relay 地址。",
    );
    {
        var hint_lines = try c.text.layoutLines(c.temp(), url_hint, .{ .px = 11.5 * c.scale }, @max(1, p.body.w * c.scale), .word, false);
        defer hint_lines.deinit();
        hint_lines.line_height = 11.5 * 1.4 * c.scale;
        const hint_h = l.num(hint_lines.metrics.line_count) * 11.5 * 1.4;
        const hint_r = p.spacedRow(hint_h, 6);
        if (!hint_r.intersect(p.view).isEmpty()) {
            try hint_lines.emitGlyphs(c.scene, hint_r.x * c.scale, hint_r.y * c.scale, c.palette.text_muted);
        }
    }
    const url_input_r = p.spacedRow(32, 11);
    if (!url_input_r.intersect(p.view).isEmpty()) {
        _ = try w.textInput(c, id("relay.url"), url_input_r, url_ed, .{
            .placeholder = "https://kephal-relay.<your-subdomain>.workers.dev",
            .font = .{ .px = 13 },
        });
    }

    // Row 2: Host display name + Registration key (optional) side by side
    const stack_meta = p.body.w < 480;
    if (stack_meta) {
        const hn_lbl_r = p.spacedRow(16, 5);
        if (!hn_lbl_r.intersect(p.view).isEmpty()) {
            try c.labelWeight(hn_lbl_r, s.local("Host display name", "主机显示名称"), 12, w.numericWeight(560), c.palette.text, false);
        }
        const hn_in_r = p.spacedRow(32, 11);
        if (!hn_in_r.intersect(p.view).isEmpty()) {
            _ = try w.textInput(c, id("relay.host_name"), hn_in_r, host_ed, .{
                .placeholder = "My Mac Studio",
                .font = .{ .px = 13 },
            });
        }

        const rk_lbl_r = p.spacedRow(16, 5);
        if (!rk_lbl_r.intersect(p.view).isEmpty()) {
            try c.labelWeight(rk_lbl_r, s.local("Registration key (optional)", "注册密钥（可选）"), 12, w.numericWeight(560), c.palette.text, false);
        }
        const rk_in_r = p.spacedRow(32, 11);
        if (!rk_in_r.intersect(p.view).isEmpty()) {
            try paintPasswordField(c, id("relay.reg_key"), id("relay.reg_key.toggle"), rk_in_r, key_ed, "RELAY_REGISTRATION_KEY", &s.relay_reg_key_visible);
        }
    } else {
        const meta_gap: f32 = 12;
        const half_w = @max(80, (p.body.w - meta_gap) / 2);
        const lbl_row = p.spacedRow(16, 5);
        if (!lbl_row.intersect(p.view).isEmpty()) {
            try c.labelWeight(rect(lbl_row.x, lbl_row.y, half_w, lbl_row.h), s.local("Host display name", "主机显示名称"), 12, w.numericWeight(560), c.palette.text, false);
            try c.labelWeight(rect(lbl_row.x + half_w + meta_gap, lbl_row.y, lbl_row.w - half_w - meta_gap, lbl_row.h), s.local("Registration key (optional)", "注册密钥（可选）"), 12, w.numericWeight(560), c.palette.text, false);
        }
        const in_row = p.spacedRow(32, 11);
        if (!in_row.intersect(p.view).isEmpty()) {
            const left_r = rect(in_row.x, in_row.y, half_w, 32);
            const right_r = rect(in_row.x + half_w + meta_gap, in_row.y, in_row.w - half_w - meta_gap, 32);
            _ = try w.textInput(c, id("relay.host_name"), left_r, host_ed, .{
                .placeholder = "My Mac Studio",
                .font = .{ .px = 13 },
            });
            try paintPasswordField(c, id("relay.reg_key"), id("relay.reg_key.toggle"), right_r, key_ed, "RELAY_REGISTRATION_KEY", &s.relay_reg_key_visible);
        }
    }

    if (status.last_error.len > 0) {
        try l.banner(p, status.last_error, .danger);
        p.pad(6);
    }

    // Bottom action & E2EE fingerprint strip inside the config block
    const act_strip = p.spacedRow(28, 13);
    const trimmed_url = std.mem.trim(u8, url_ed.text(), " \t");
    const has_url = trimmed_url.len > 0;
    if (!act_strip.intersect(p.view).isEmpty()) {
        const save_lbl = if (has_url) s.local("Save & Connect", "保存并连接") else s.local("Save settings", "保存配置");
        const sw = @min(act_strip.w, try l.buttonWidth(c, save_lbl, .wifi));
        const show_disc = connected or cfg.enabled or en_val;
        const disc_lbl = s.local("Disconnect", "断开连接");
        const disc_w = if (show_disc) @min(act_strip.w * 0.42, try l.buttonWidth(c, disc_lbl, .wifi_off)) else 0;
        const right_used = sw + (if (show_disc) disc_w + 8 else 0);
        const meta_w = act_strip.w - right_used - 12;
        if (meta_w >= 80) {
            try c.icon(.shield_check, rect(act_strip.x, act_strip.y + 7.5, 13, 13), c.palette.ok_text);
            const base_e2ee = s.local("End-to-End Encrypted · P-256 ECDH + AES-256-GCM", "端到端加密 · P-256 ECDH + AES-256-GCM");
            const e2ee_txt = if (status.host_fingerprint.len > 0)
                try f.fmt("{s} · ID {s}", .{ base_e2ee, status.host_fingerprint[0..@min(8, status.host_fingerprint.len)] })
            else
                base_e2ee;
            try c.labelStyled(rect(act_strip.x + 19, act_strip.y, meta_w - 19, 28), e2ee_txt, .{
                .px = 11,
                .mono = true,
                .color = c.palette.text_subtle,
            });
        }
        if (show_disc and try l.glassButton(c, id("relay.disconnect"), rect(act_strip.right() - sw - 8 - disc_w, act_strip.y, disc_w, 28), disc_lbl, .wifi_off, true)) {
            s.relay_enabled_override = false;
            try f.emit(.{ .relay_save_config = .{
                .enabled = false,
                .relay_url = trimmed_url,
                .host_name = std.mem.trim(u8, host_ed.text(), " \t"),
                .registration_key = std.mem.trim(u8, key_ed.text(), " \t"),
            } });
        }
        if (try l.accentButton(c, id("relay.save"), rect(act_strip.right() - sw, act_strip.y, sw, 28), save_lbl, .wifi, true)) {
            const want_on = has_url;
            s.relay_enabled_override = want_on;
            try f.emit(.{ .relay_save_config = .{
                .enabled = want_on,
                .relay_url = trimmed_url,
                .host_name = std.mem.trim(u8, host_ed.text(), " \t"),
                .registration_key = std.mem.trim(u8, key_ed.text(), " \t"),
            } });
        }
    }

    try p.cardDivider();

    // Row 3: Pair a new device
    const pairing = status.pairing;
    const can_pair = has_url or cfg.relay_url.len > 0;
    const pair_lbl = s.local("Generate pairing code", "生成配对码");
    const inv_lbl = s.local("Direct QR invite", "直连二维码");
    const cancel_lbl = s.local("Cancel pairing", "取消配对");
    const pair_w = try l.buttonWidth(c, pair_lbl, .key_round);
    const inv_w = try l.buttonWidth(c, inv_lbl, .link_2);
    const cancel_w = try l.buttonWidth(c, cancel_lbl, .x);
    const pair_ctrl_w = if (pairing.active) cancel_w else inv_w + 8 + pair_w;
    const pair_r = try p.flatRow(
        s.local("Pair a new device", "配对新设备"),
        s.local(
            "Generate a 5-minute SPAKE2 short code & QR code to issue a unique 256-bit key per device.",
            "生成 5 分钟一次性 SPAKE2 短码与二维码，为每台设备签发独立 256 位密钥。",
        ),
        @min(p.body.w, pair_ctrl_w),
        28,
        pairing.active or pairing.@"error".len > 0,
    );
    if (!pair_r.intersect(p.view).isEmpty()) {
        if (pairing.active) {
            const cw = @min(pair_r.w, cancel_w);
            if (try l.glassButton(c, id("relay.pair.cancel"), rect(pair_r.right() - cw, pair_r.y, cw, 28), cancel_lbl, .x, true)) {
                try f.emit(.relay_pair_cancel);
            }
        } else {
            const pw = @min(pair_r.w, pair_w);
            const iw = @min(@max(0, pair_r.w - pw - 8), inv_w);
            if (iw > 36 and try l.glassButton(c, id("relay.invite"), rect(pair_r.right() - pw - 8 - iw, pair_r.y, iw, 28), inv_lbl, .link_2, can_pair)) {
                try f.emit(.relay_invite_create);
            }
            if (try l.accentButton(c, id("relay.pair"), rect(pair_r.right() - pw, pair_r.y, pw, 28), pair_lbl, .key_round, can_pair)) {
                try f.emit(.relay_pair_start);
            }
        }
    }
    if (pairing.@"error".len > 0) {
        p.pad(8);
        try l.banner(p, pairing.@"error", .danger);
    }
    if (pairing.active) {
        const compact = c.viewport.w < 840;
        const qr = decodeQrTexture(s, c, pairing.qr_png_base64);
        p.pad(14);
        const qr_box = p.spacedRow(if (qr == null) 124 else if (compact) 318 else 176, 14);
        if (!qr_box.intersect(p.view).isEmpty()) {
            var meta = qr_box;
            if (qr) |uv| {
                const frame = rect(qr_box.x, qr_box.y, 176, 176);
                try c.border(frame, 12, ui.theme.hex(0xffffff), c.palette.border_subtle, 1 / c.scale);
                try c.scene.glyph(c.pixels(frame.inset(.all(8))), uv, @splat(1), true);
                meta = if (compact)
                    rect(qr_box.x, frame.bottom() + 14, qr_box.w, 128)
                else
                    rect(frame.right() + 18, qr_box.y, @max(1, qr_box.right() - frame.right() - 18), 176);
            }
            const copy_code_lbl = s.local("Copy code", "复制配对码");
            const copy_uri_lbl = s.local("Copy QR URI", "复制配对链接");
            const copy_code_w = try l.buttonWidth(c, copy_code_lbl, .copy);
            const copy_uri_w = try l.buttonWidth(c, copy_uri_lbl, .copy);
            try c.labelWeight(
                rect(meta.x, meta.y, meta.w, 20),
                s.local("Scan with mobile or enter short code on a peer PC", "使用手机扫码或在远程电脑输入短码"),
                13,
                w.numericWeight(560),
                c.palette.text,
                false,
            );
            var cursor_y = meta.y + 28;
            if (pairing.pairing_code.len > 0) {
                const code_w = @max(120, meta.w - copy_code_w - 8);
                const code_r = rect(meta.x, cursor_y, code_w, 34);
                try c.border(code_r, 8, c.palette.code_bg, c.palette.border_subtle, 1 / c.scale);
                try c.labelStyled(code_r, pairing.pairing_code, .{
                    .px = 20,
                    .weight = .bold,
                    .mono = true,
                    .align_x = .center,
                    .color = c.palette.accent,
                });
                if (try l.glassButton(c, id("relay.copy.code"), rect(code_r.right() + 8, cursor_y + 3, copy_code_w, 28), copy_code_lbl, .copy, true)) {
                    try l.copyText(f, pairing.pairing_code);
                }
                cursor_y += 42;
            }
            if (pairing.qr_uri.len > 0) {
                const uri_w = @min(meta.w * 0.45, copy_uri_w);
                try c.labelStyled(rect(meta.x, cursor_y + 3, @max(40, meta.w - uri_w - 8), 22), pairing.qr_uri, .{
                    .px = 11,
                    .mono = true,
                    .color = c.palette.text_muted,
                });
                if (try l.glassButton(c, id("relay.copy.uri"), rect(meta.right() - uri_w, cursor_y, uri_w, 28), copy_uri_lbl, .copy, true)) {
                    try l.copyText(f, pairing.qr_uri);
                }
                cursor_y += 34;
            }
            if (pairing.last_paired_sas.len > 0) {
                const sas_r = rect(meta.x, cursor_y, meta.w, 20);
                try c.label(sas_r, try f.fmt("SAS: {s}", .{pairing.last_paired_sas}), 12, c.palette.ok_text, false);
                cursor_y += 22;
            }
            const hint_txt = if (std.ascii.eqlIgnoreCase(pairing.kind, "direct"))
                s.local("Direct credential QR · Single scan without rendezvous", "直连凭证二维码 · 扫码即导入独立设备密钥")
            else
                s.local("One-time code expires in 5 minutes · Protected by SPAKE2 P-256", "一次性配对码 5 分钟内有效 · 由 SPAKE2 P-256 保护");
            try c.label(rect(meta.x, cursor_y, meta.w, 18), hint_txt, 11.5, c.palette.text_subtle, false);
        }
    }

    // ── Section 2: Paired Devices (always includes count) ────────────────────
    const peers = status.peers orelse &.{};
    try p.section(try f.fmt("{s} ({d})", .{ s.local("Paired Devices", "已配对设备"), peers.len }));
    if (peers.len == 0) {
        p.pad(16);
        const nr = p.spacedRow(18, 16);
        if (!nr.intersect(p.view).isEmpty()) {
            try c.label(
                nr,
                s.local(
                    "No paired devices yet. Generate a pairing code to connect your phone or another PC.",
                    "暂无已配对设备。生成配对码即可连接手机或其他电脑。",
                ),
                12.5,
                c.palette.text_muted,
                false,
            );
        }
    } else {
        const revoke_lbl = s.local("Revoke", "撤销");
        const revoke_w = try l.buttonWidth(c, revoke_lbl, .trash_2);
        for (peers, 0..) |peer, pi| {
            const seen = if (peer.last_seen_at.len >= 16 and peer.last_seen_at[4] == '-' and (peer.last_seen_at[10] == 'T' or peer.last_seen_at[10] == ' '))
                try f.fmt("{s} {s}", .{ peer.last_seen_at[0..10], peer.last_seen_at[11..16] })
            else
                peer.last_seen_at;
            const peer_desc = if (peer.online and peer.sas.len > 0)
                try f.fmt("{s} · SAS {s}", .{ peer.peer_id, peer.sas })
            else if (seen.len > 0)
                try f.fmt("{s} · {s}", .{ peer.peer_id, seen })
            else
                peer.peer_id;
            const state_lbl = if (peer.online) s.local("Online", "在线") else s.local("Offline", "离线");
            const state_pw = try pillWidth(c, state_lbl, 10.5);
            const show_revoke = !std.ascii.eqlIgnoreCase(peer.mode, "static");
            const ctrl_w = state_pw + (if (show_revoke) 8 + revoke_w else 0);
            const pr = try p.flatRow(m.fallback(peer.label, peer.peer_id), peer_desc, ctrl_w, 28, pi + 1 < peers.len);
            if (!pr.intersect(p.view).isEmpty()) {
                try statusPill(c, rect(pr.x, pr.y + 4, state_pw, 20), state_lbl, if (peer.online) .success else .neutral, 10.5);
                if (show_revoke and try l.glassButton(c, m.keyed(id("peer.revoke"), peer.peer_id), rect(pr.right() - revoke_w, pr.y, revoke_w, 28), revoke_lbl, .trash_2, true)) {
                    try f.emit(.{ .relay_peer_revoke = peer.peer_id });
                }
            }
        }
    }

    // ── Section 3: Connect to a Remote Host (Peer Client) — single merged card
    const client = status.client;
    const saved_hosts = client.saved_hosts orelse &.{};
    try p.section(s.local("Connect to a Remote Host (Peer Client)", "连接远程主机（客户端模式）"));
    if (client.@"error".len > 0) {
        p.pad(10);
        try l.banner(p, client.@"error", .danger);
    }

    const ping_lbl = s.local("Ping", "测速");
    const ping_w = try l.buttonWidth(c, ping_lbl, .refresh);
    if (client.connected) {
        const disc_lbl = s.local("Disconnect", "断开连接");
        const disc_w = try l.buttonWidth(c, disc_lbl, .wifi_off);
        const conn_lbl = s.local("Connected", "已连接");
        const conn_pw = try pillWidth(c, conn_lbl, 11);
        const cdesc = if (client.rtt_ms > 0)
            try f.fmt("{s} · {d}ms", .{ m.fallback(client.relay_url, ""), client.rtt_ms })
        else
            m.fallback(client.relay_url, "");
        const cr = try p.flatRow(
            m.fallback(client.host_name, client.host_id),
            cdesc,
            conn_pw + 8 + ping_w + 8 + disc_w,
            28,
            true,
        );
        if (!cr.intersect(p.view).isEmpty()) {
            try statusPill(c, rect(cr.x, cr.y + 3, conn_pw, 22), conn_lbl, .success, 11);
            if (try l.glassButton(c, id("relay.client.ping"), rect(cr.x + conn_pw + 8, cr.y, ping_w, 28), ping_lbl, .refresh, true)) {
                try f.emit(.relay_client_ping);
            }
            if (try l.glassButton(c, id("relay.client.disconnect"), rect(cr.right() - disc_w, cr.y, disc_w, 28), disc_lbl, .wifi_off, true)) {
                try f.emit(.relay_client_disconnect);
            }
        }
    }

    // Pair new remote host form (Padding 13/16, Gap 10)
    const uri_ed = try s.editor(id("relay.client.uri"), "", false);
    const curl_ed = try s.editor(id("relay.client.url"), "", false);
    const code_ed = try s.editor(id("relay.client.code"), "", false);

    p.pad(13);
    const mode_labels = [_]m.Str{
        s.local("Pair with QR URI", "二维码链接"),
        s.local("Pair with Short Code", "短码配对"),
    };
    const pair_cta_lbl = s.local("Pair & Connect", "配对并连接");
    const pair_cta_w = try l.buttonWidth(c, pair_cta_lbl, .plug);
    const seg_w = try segmentWidth(c, &mode_labels);

    const top_row = p.spacedRow(31, 10);
    var trigger_client_pair = false;
    if (!top_row.intersect(p.view).isEmpty()) {
        const actual_seg_w = @min(seg_w, @max(110, top_row.w - pair_cta_w - 10));
        const seg_r = rect(top_row.x, top_row.y, actual_seg_w, 31);
        if (try p.segmentAt(id("relay.client.mode"), seg_r, &mode_labels, s.relay_client_pair_mode)) |mode| {
            s.relay_client_pair_mode = mode;
            c.requestFrame();
        }
        const cta_w = @min(pair_cta_w, @max(64, top_row.w - actual_seg_w - 10));
        const cta_r = rect(top_row.right() - cta_w, top_row.y + 1, cta_w, 28);
        if (try l.accentButton(c, id("relay.client.pair"), cta_r, pair_cta_lbl, .plug, true)) {
            trigger_client_pair = true;
        }
    }

    const inp_row = p.spacedRow(32, 13);
    if (!inp_row.intersect(p.view).isEmpty()) {
        if (s.relay_client_pair_mode == 0) {
            const res = try w.textInput(c, id("relay.client.uri"), inp_row, uri_ed, .{
                .placeholder = "kephal-relay://pair?v=1&r=...&c=7K4M-9P2X",
                .font = .{ .px = 13 },
            });
            if (res.submitted) trigger_client_pair = true;
        } else {
            const gap: f32 = 10;
            const code_w = @max(140, (inp_row.w - gap) / 3);
            const url_w = @max(120, inp_row.w - gap - code_w);
            const r_url = rect(inp_row.x, inp_row.y, url_w, 32);
            const r_code = rect(inp_row.x + url_w + gap, inp_row.y, inp_row.w - url_w - gap, 32);
            const res_url = try w.textInput(c, id("relay.client.url"), r_url, curl_ed, .{
                .placeholder = "https://kephal-relay.<your-subdomain>.workers.dev",
                .font = .{ .px = 13 },
            });
            const res_code = try w.textInput(c, id("relay.client.code"), r_code, code_ed, .{
                .placeholder = "7K4M-9P2X",
                .font = .{ .px = 13 },
            });
            if (res_url.submitted or res_code.submitted) trigger_client_pair = true;
        }
    }

    if (trigger_client_pair) {
        if (s.relay_client_pair_mode == 0) {
            const trimmed = std.mem.trim(u8, uri_ed.text(), " \t");
            if (trimmed.len > 0) {
                try f.emit(.{ .relay_client_pair = .{ .qr_uri = trimmed } });
            } else {
                _ = c.layout.setFocus(id("relay.client.uri"));
            }
        } else {
            const trimmed_u = std.mem.trim(u8, curl_ed.text(), " \t");
            const trimmed_c = std.mem.trim(u8, code_ed.text(), " \t");
            if (trimmed_u.len > 0 and trimmed_c.len > 0) {
                try f.emit(.{ .relay_client_pair = .{
                    .relay_url = trimmed_u,
                    .pairing_code = trimmed_c,
                } });
            } else if (trimmed_u.len == 0) {
                _ = c.layout.setFocus(id("relay.client.url"));
            } else {
                _ = c.layout.setFocus(id("relay.client.code"));
            }
        }
    }

    // Saved Remote Hosts list inside the same card (only when non-empty)
    if (saved_hosts.len > 0) {
        try p.cardDivider();
        const conn_lbl = s.local("Connect", "连接");
        const rem_lbl = s.local("Remove", "移除");
        const conn_w = try l.buttonWidth(c, conn_lbl, .wifi);
        const rem_w = try l.buttonWidth(c, rem_lbl, .trash_2);
        for (saved_hosts, 0..) |host, hi| {
            const is_cur = client.connected and m.equal(client.host_id, host.id);
            const ctrl_w = (if (!is_cur) conn_w + 8 else @as(f32, 0)) + rem_w;
            const hr = try p.flatRow(
                m.fallback(host.host_name, host.peer_id),
                m.fallback(host.relay_url, host.peer_id),
                ctrl_w,
                28,
                hi + 1 < saved_hosts.len,
            );
            if (hr.intersect(p.view).isEmpty()) continue;
            if (!is_cur) {
                if (try l.glassButton(c, m.keyed(id("relay.host.connect"), host.id), rect(hr.x, hr.y, conn_w, 28), conn_lbl, .wifi, true)) {
                    try f.emit(.{ .relay_client_connect = host.id });
                }
            }
            if (try l.glassButton(c, m.keyed(id("relay.host.remove"), host.id), rect(hr.right() - rem_w, hr.y, rem_w, 28), rem_lbl, .trash_2, true)) {
                try f.emit(.{ .relay_client_remove = host.id });
            }
        }
    }
}
