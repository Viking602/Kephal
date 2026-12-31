//! Model Fingerprint Detection modal (Dubias / `lmfpd` integration) for Model Studio.
//! Follows Atelier Liquid Glass design invariants: centered `glassModal` (`dialog_material = true`),
//! 7 themes × Light/Dark, bilingual EN/ZH, tabular numerals, and strictly 0 FPS at rest.
const std = @import("std");
const ui = @import("ui");
const rich = @import("rich");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const pcol = m.protocol;
const rect = w.rect;

const alpha = ui.theme.withAlpha;

fn textWidth(c: *w.UiContext, label: m.Str, px: f32, weight: w.FontWeight) !f32 {
    const sz = try c.text.measure(label, .{ .px = px * c.scale, .weight = weight }, 0);
    return @ceil(sz.width / c.scale);
}

const Status = pcol.ProviderFingerprintStatus;
const Sample = pcol.ProviderFingerprintSample;
const Candidate = pcol.ProviderFingerprintCandidate;

fn phaseLabel(s: *const m.SettingsState, st: Status) m.Str {
    if (m.equal(st.phase, "loading_data")) return s.local("Loading", "加载中");
    if (m.equal(st.phase, "sampling")) return s.local("Sampling", "采样中");
    if (m.equal(st.phase, "cancelled")) return s.local("Cancelled", "已取消");
    if (m.equal(st.decision, "partial")) return s.local("Partial result", "部分结果");
    if (m.equal(st.decision, "not_model") or m.equal(st.decision, "unscorable")) return s.local("No match", "无法评分");
    if (m.equal(st.phase, "failed")) return s.local("Failed", "检测失败");
    if (m.equal(st.phase, "done")) return s.local("Complete", "检测完成");
    return s.local("Ready", "就绪");
}

fn sampleStateLabel(s: *const m.SettingsState, state: m.Str) m.Str {
    if (m.equal(state, "queued")) return s.local("Queued", "排队中");
    if (m.equal(state, "waiting")) return s.local("Waiting", "等待响应");
    if (m.equal(state, "streaming")) return s.local("Receiving", "接收中");
    if (m.equal(state, "complete")) return s.local("Complete", "已完成");
    if (m.equal(state, "truncated")) return s.local("Limit reached", "已达目标");
    if (m.equal(state, "cancelled")) return s.local("Cancelled", "已取消");
    if (m.equal(state, "failed")) return s.local("Failed", "失败");
    return state;
}

fn issueText(s: *const m.SettingsState, err: m.Str) m.Str {
    if (m.equal(err, "The server did not return valid JSON or SSE.") or m.equal(err, "The SSE response contains invalid JSON."))
        return s.local("The response format is invalid. Check the provider URL and protocol.", "响应格式异常，请检查供应商地址和接口协议。");
    if (m.equal(err, "The server returned HTML instead of a model response."))
        return s.local("The server returned a web page. Check sign-in and proxy settings.", "服务返回了网页，请检查登录状态和代理设置。");
    if (m.equal(err, "The server returned an empty response."))
        return s.local("The server returned no data. Try again later.", "服务未返回数据，请稍后重试。");
    if (m.equal(err, "The model response exceeded the size limit."))
        return s.local("The model response was too large.", "模型返回的内容超出了大小限制。");
    if (m.equal(err, "The model refused the request.")) return s.local("The model declined the request.", "模型拒绝了本次请求。");
    if (m.equal(err, "FingerprintJobExpired")) return s.local("This round is no longer available. Run again to start a new one.", "本轮检测已失效，可点“重新检测”开始新一轮。");
    if (m.equal(err, "CodexOAuthNotSignedIn")) return s.local("Sign in to Codex and try again.", "请先登录 Codex，再重新检测。");
    if (std.mem.startsWith(u8, err, "HTTP 401:")) return s.local("HTTP 401 · Check your sign-in or API key.", "HTTP 401 · 请检查登录状态或 API 密钥。");
    if (std.mem.startsWith(u8, err, "HTTP 403:")) return s.local("HTTP 403 · Check model access and proxy settings.", "HTTP 403 · 请检查模型权限和代理设置。");
    if (std.mem.startsWith(u8, err, "HTTP 429:")) return s.local("HTTP 429 · Rate limited. Check your quota or try later.", "HTTP 429 · 请求受限，请检查额度或稍后重试。");
    if (std.mem.startsWith(u8, err, "Timed out after ") or m.equal(err, "Timeout"))
        return s.local("The model did not respond in time. Try again later.", "等待模型响应超时，请稍后重试。");
    if (std.mem.startsWith(u8, err, "Too few valid numbers:") or std.mem.startsWith(u8, err, "No valid samples."))
        return s.local("Not enough valid data to rank the model. Run another round.", "有效数据不足，无法评分，请重新检测。");
    if (std.mem.startsWith(u8, err, "The response did not complete"))
        return s.local("The response ended early. Run another round.", "响应提前结束，请重新检测。");
    return err;
}

fn findProviderConfig(s: *const m.SettingsState, provider_id: m.Str) pcol.ProviderConfig {
    if (s.data.settings.model_providers) |list| {
        for (list) |prov| {
            if (std.ascii.eqlIgnoreCase(prov.id, provider_id)) return prov;
        }
    }
    return .{ .id = provider_id };
}

const row_h = 38;
const header_h = 54;
const footer_h = 64;
const gap = 10;

fn notice(a: std.mem.Allocator, s: *const m.SettingsState, st: Status) !m.Str {
    if (m.equal(st.phase, "cancelled")) return s.local("Detection stopped. No score was calculated.", "本轮检测已取消，未进行评分。");
    if (m.equal(st.decision, "not_model")) return s.local("The returned numbers differ from the reference patterns. No ranking is available.", "返回的数字与参考模型的规律不符，本轮未生成排名。");
    // The service sends one error per sample. Explain a shared failure once.
    var messages: [3]m.Str = undefined;
    var n: usize = 0;
    for (st.samples orelse &.{}) |sample| {
        if (!m.equal(sample.state, "failed") or sample.@"error".len == 0) continue;
        const msg = issueText(s, sample.@"error");
        for (messages[0..n]) |prev| {
            if (m.equal(prev, msg)) break;
        } else {
            messages[n] = msg;
            n += 1;
            if (n == messages.len) break;
        }
    }
    if (n == 1) return messages[0];
    if (n > 1) return std.mem.join(a, "\n", messages[0..n]);
    if (st.@"error".len != 0) return issueText(s, st.@"error");
    if (m.equal(st.decision, "unscorable")) return s.local("Three valid samples are needed. Run another round.", "需要三份有效样本，请重新检测。");
    return "";
}

const Dialog = struct {
    f: *m.Frame,
    st: Status,
    samples: []const Sample,
    candidates: []const Candidate,
    ranked: bool,
    loading: bool,
    message: m.Str,
    message_h: f32,
    height: f32,

    fn init(f: *m.Frame, width: f32) !Dialog {
        const st = f.s.fingerprintStatus() orelse Status{ .phase = "loading_data" };
        const samples = st.samples orelse &.{};
        const ranked = !st.isRunning() and st.prediction.len != 0 and (m.equal(st.decision, "scored") or m.equal(st.decision, "partial"));
        const candidates = st.candidates orelse &.{};
        const shown = candidates[0..if (ranked) @min(5, candidates.len) else 0];
        const msg = try notice(f.c.temp(), f.s, st);
        const msg_h = try messageHeight(f.c, msg, width);
        const loading = m.equal(st.phase, "loading_data") or (samples.len == 0 and !ranked and msg_h == 0);
        var h: f32 = 0;
        if (loading) h += 52 + gap;
        if (ranked) h += 62 + gap;
        if (samples.len > 0) h += 8 + l.num(samples.len) * row_h + gap;
        if (msg_h > 0) h += msg_h + gap;
        if (shown.len > 0) h += 20 + l.num(shown.len) * 26 + gap;
        return .{
            .f = f,
            .st = st,
            .samples = samples,
            .candidates = shown,
            .ranked = ranked,
            .loading = loading,
            .message = msg,
            .message_h = msg_h,
            .height = h - gap,
        };
    }

    fn messageHeight(c: *w.UiContext, msg: m.Str, width: f32) !f32 {
        if (msg.len == 0) return 0;
        var lines = try c.text.layoutLinesReadOnly(c.temp(), msg, .{ .px = 12 * c.scale }, @max(1, (width - 26) * c.scale), .word, false);
        defer lines.deinit();
        return l.num(lines.get().metrics.line_count) * 18 + 4;
    }
};

/// Showing a hidden round must never submit another set of samples.
/// The start acknowledgement may still be in flight, with no job ID yet.
pub fn open(f: *m.Frame, req: m.ProviderFingerprintRequest) !void {
    const s = f.s;
    s.setFingerprintTarget(if (req.codex_oauth) "codex_oauth" else req.provider.id, req.model, req.effort, req.codex_oauth);
    s.fingerprint_open = true;
    f.c.requestFrame();
    if (s.fingerprintStatus()) |st| {
        if (st.isRunning() and st.job_id.len != 0) try f.emit(.{ .provider_fingerprint_status = st.job_id });
        return;
    }
    try f.emit(.{ .provider_fingerprint_start = req });
}

pub fn paintModal(c: *w.UiContext, viewport: w.Rect, s: *m.SettingsState) !void {
    const mw = @min(@as(f32, 480), viewport.w - 24);
    if (mw <= 40 or viewport.h <= 64) return;
    var dialog = try Dialog.init(m.Frame.get(c), mw - 40);
    const mh = @min(40 + header_h + dialog.height + footer_h, viewport.h - 24);
    const old = c.user_data;
    c.user_data = &dialog;
    defer c.user_data = old;
    const res = try w.glassModal(c, viewport, l.centered(viewport, mw, mh), .{
        .id = m.id("provider.fingerprint.modal"),
        .open = &s.fingerprint_open,
        .radius = 14,
        .motion = .dialog,
        .dialog_material = true,
        .content = modalContent,
    });
    if (res.dismissed) s.fingerprint_open = false;
}

fn modalContent(c: *w.UiContext, r: w.Rect) !void {
    const d: *const Dialog = @ptrCast(@alignCast(c.user_data.?));
    const f = d.f;
    const s = f.s;
    const st = d.st;
    const inner = r.inset(.all(20));
    const target_provider = m.fallback(s.fingerprintProviderId(), st.provider_id);
    const target_model = m.fallback(s.fingerprintModel(), st.model);
    const codex = s.fingerprint_codex_oauth or m.equal(target_provider, "codex_oauth");
    const provider = if (codex) "Codex OAuth" else m.fallback(target_provider, s.local("Custom provider", "自定义供应商"));
    const api = if (m.equal(st.api, "responses")) "Responses" else st.api;
    const line = if (api.len > 0) try f.fmt("{s}  ·  {s}  ·  {s}", .{ target_model, provider, api }) else try f.fmt("{s}  ·  {s}", .{ target_model, provider });
    const pal = c.palette;
    const badge = rect(inner.x, inner.y + 4, 28, 28);
    try c.border(badge, 8, alpha(pal.accent, if (pal.dark) 0.18 else 0.10), alpha(pal.accent, 0.22), 1 / c.scale);
    try c.icon(.radar, l.centered(badge, 16, 16), pal.accent);
    const phase = phaseLabel(s, st);
    const state_w = (try textWidth(c, phase, 12, .medium)) + 2;
    const sx = inner.right() - state_w;
    const state_color = if (m.equal(st.phase, "failed")) pal.danger else if (st.isRunning()) pal.accent else if (m.equal(st.decision, "partial")) pal.warning else if (d.ranked) pal.success else pal.text_muted;
    if (st.isRunning()) try l.loadingIcon(c, .loader_circle, rect(sx - 19, inner.y + 3, 13, 13), state_color);
    try c.labelStyled(rect(sx, inner.y, state_w, 19), phase, .{ .px = 12, .weight = .medium, .color = state_color, .align_x = .right });
    const tx = badge.right() + 10;
    try c.labelWeight(rect(tx, inner.y, @max(0, sx - tx - 26), 19), s.local("Model fingerprint", "模型指纹检测"), 15, w.numericWeight(640), pal.text, false);
    try c.label(rect(tx, inner.y + 21, inner.right() - tx, 17), line, 12, pal.text_muted, false);

    const body = rect(inner.x - 8, inner.y + header_h, inner.w + 16, @max(0, inner.h - header_h - footer_h));
    if (!body.isEmpty()) try paintBody(d, body, target_model);
    try paintFooter(f, inner, st, target_provider, target_model, codex);
}

fn paintBody(d: *const Dialog, view: w.Rect, target_model: m.Str) !void {
    const f = d.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    const st = d.st;
    const scroll = &s.fingerprint_scroll;
    scroll.height = d.height;
    scroll.offset = std.math.clamp(scroll.offset, 0, @max(0, d.height - view.h));
    var pane = try l.Pane.begin(f, view, view.w - 16, m.id("fingerprint.body"), scroll);
    defer pane.restore();
    if (d.loading) {
        const r = pane.spacedRow(52, gap);
        try l.glassCard(c, r);
        const box = r.inset(.symmetric(12, 0));
        const known = st.total_bytes > 0;
        const label = if (m.equal(st.phase, "loading_data")) s.local("Loading the reference bank…", "正在加载参考库…") else s.local("Preparing samples…", "正在准备样本…");
        if (known) {
            const mb = try f.fmt("{d:.1} / {d:.1} MB", .{ l.num(st.downloaded_bytes) / 1048576, l.num(st.total_bytes) / 1048576 });
            const mw = try textWidth(c, mb, 12, .medium) + 8;
            try c.label(rect(box.x, box.y + 6, @max(0, box.w - mw - 6), 22), label, 12.5, pal.text, false);
            try c.labelStyled(rect(box.right() - mw, box.y + 6, mw, 22), mb, .{ .px = 12, .tnum = true, .align_x = .right, .color = pal.text_muted });
            try w.progressBar(c, rect(box.x, box.y + 34, box.w, 4), l.num(st.downloaded_bytes) / l.num(st.total_bytes), .accent);
        } else try c.label(box, label, 12.5, pal.text_muted, false);
    }
    if (d.ranked) try paintVerdict(d, pane.spacedRow(62, gap));
    if (d.samples.len > 0) {
        const card = pane.spacedRow(8 + l.num(d.samples.len) * row_h, gap);
        try l.glassCard(c, card);
        for (d.samples, 0..) |sample, i| {
            const row = rect(card.x + 13, card.y + 4 + l.num(i) * row_h, card.w - 26, row_h);
            if (i != 0) try c.divider(rect(row.x, row.y, row.w, 1 / c.scale));
            try paintSample(f, row, sample, target_model);
        }
    }
    if (d.message_h > 0) {
        const r = pane.spacedRow(d.message_h, gap);
        const quiet = m.equal(st.phase, "cancelled");
        try c.icon(if (quiet) .info else .alert_triangle, rect(r.x + 2, r.y + 4, 14, 14), if (quiet) pal.text_muted else pal.warning);
        var line_ref = try c.text.layoutLinesReadOnly(c.temp(), d.message, .{ .px = 12 * c.scale }, @max(1, (r.w - 26) * c.scale), .word, false);
        defer line_ref.deinit();
        var lines = line_ref.get().*;
        lines.line_height = 18 * c.scale;
        try lines.emitGlyphs(c.scene, (r.x + 23) * c.scale, (r.y + 2) * c.scale, pal.text_muted);
    }
    if (d.candidates.len > 0) try paintCandidates(d, &pane);
    // Pane.finish includes an eight-point trailing inset.
    pane.y = pane.start + d.height - 8;
    try pane.finish();
}

fn paintSample(f: *m.Frame, row: w.Rect, sample: Sample, model: m.Str) !void {
    const c = f.c;
    const pal = c.palette;
    const s = f.s;
    const failed = m.equal(sample.state, "failed");
    const finished = m.equal(sample.state, "complete") or m.equal(sample.state, "truncated");
    const active = m.equal(sample.state, "streaming") or m.equal(sample.state, "waiting");
    const tone = if (failed) pal.danger else if (finished) pal.success else if (active) pal.accent else pal.text_subtle;
    const index = try f.fmt("{s} {d}", .{ s.local("Sample", "样本"), sample.index + 1 });
    const ix: f32 = if (s.language() == .en) 70 else 54;
    try c.labelStyled(rect(row.x, row.y, ix - 4, row.h), index, .{ .px = 12.5, .weight = .medium, .tnum = true, .color = pal.text });
    const status_x = row.x + ix;
    try c.box(rect(status_x, row.y + 16, 6, 6), 3, tone);
    const state_w: f32 = if (s.language() == .en) 88 else 62;
    try c.label(rect(status_x + 12, row.y, state_w, row.h), sampleStateLabel(s, sample.state), 12, if (failed) pal.danger else pal.text_muted, false);

    const count = if (sample.expected_count > 0) try f.fmt("{d} / {d}", .{ sample.count, sample.expected_count }) else "—";
    const meta = if (sample.first_byte_ms) |ms| try f.fmt("{s}  ·  {d} ms", .{ count, ms }) else count;
    const wide = row.w >= 350;
    const meta_w: f32 = if (wide and sample.first_byte_ms != null) 146 else 80;
    try c.labelStyled(rect(row.right() - meta_w, row.y, meta_w, row.h), if (wide) meta else count, .{
        .px = 12,
        .tnum = true,
        .color = pal.text_muted,
        .align_x = .right,
    });
    const x = status_x + 14 + state_w;
    const width = row.right() - meta_w - 8 - x;
    if (width < 24) return;
    const mismatch = sample.response_model.len > 0 and model.len > 0 and std.ascii.findIgnoreCase(sample.response_model, model) == null;
    if (mismatch) try c.label(rect(x, row.y + 3, width, 16), sample.response_model, 11, pal.warning, false);
    const fraction = if (sample.expected_count > 0) l.num(sample.count) / l.num(sample.expected_count) else if (finished) @as(f32, 1) else 0;
    try w.progressBar(c, rect(x, row.y + (if (mismatch) @as(f32, 24) else 17), width, 4), fraction, if (failed) .danger else if (finished) .success else .accent);
}

fn paintVerdict(d: *const Dialog, card: w.Rect) !void {
    const f = d.f;
    const s = f.s;
    const c = f.c;
    const pal = c.palette;
    const st = d.st;
    try l.glassCard(c, card);
    const slug = rich.ai_logo.catalogModelBrandSlug(st.family_prediction, st.prediction, st.prediction_name);
    try c.brandSlug(slug, rect(card.x + 14, card.y + 21, 20, 20), null);
    const value = if (st.probability) |prob| try f.fmt("{d:.1}%", .{prob * 100.0}) else if (st.ranking_score) |score| try f.fmt("{d:.2}", .{score}) else "";
    const x = card.x + 45;
    const width = @max(0, card.right() - x - 96);
    const family = m.fallback(st.family_prediction_name, st.family_prediction);
    const title = if (family.len == 0) s.local("Closest match", "最接近的模型") else try f.fmt("{s}  ·  {s}", .{ s.local("Closest match", "最接近的模型"), family });
    try c.label(rect(x, card.y + 9, width, 17), title, 12, pal.text_muted, false);
    try c.labelWeight(rect(x, card.y + 28, width, 22), m.fallback(st.prediction_name, st.prediction), 14, .semibold, pal.text, false);
    if (value.len != 0) {
        const caption = if (st.probability != null) s.local("Confidence", "置信度") else s.local("Score", "匹配分");
        try c.labelStyled(rect(card.right() - 94, card.y + 9, 80, 17), caption, .{ .px = 12, .color = pal.text_muted, .align_x = .right });
        try c.labelStyled(rect(card.right() - 94, card.y + 28, 80, 22), value, .{ .px = 16, .weight = .semibold, .tnum = true, .color = pal.text, .align_x = .right });
    }
}

fn paintCandidates(d: *const Dialog, pane: *l.Pane) !void {
    const f = d.f;
    const c = f.c;
    const pal = c.palette;
    try c.labelWeight(pane.spacedRow(20, 0), f.s.local("Reference matches", "候选模型排名"), 12, .semibold, pal.text_muted, false);
    for (d.candidates, 0..) |item, i| {
        const row = pane.spacedRow(26, 0);
        try c.labelStyled(rect(row.x + 1, row.y, 15, row.h), try f.fmt("{d}", .{i + 1}), .{ .px = 12, .tnum = true, .color = pal.text_subtle });
        const slug = rich.ai_logo.catalogModelBrandSlug(item.family, item.model, item.display_name);
        try c.brandSlug(slug, rect(row.x + 20, row.y + 6, 14, 14), null);
        const score = if (item.probability) |prob| try f.fmt("{d:.2}  ·  {d:.1}%", .{ item.score, prob * 100.0 }) else try f.fmt("{d:.2}", .{item.score});
        const ink = if (i == 0) pal.text else pal.text_muted;
        try c.labelStyled(rect(row.right() - 110, row.y, 110, row.h), score, .{ .px = 12, .tnum = true, .color = ink, .align_x = .right });
        const bar_w: f32 = if (row.w > 340) 80 else 0;
        const bar_x = row.right() - 116 - bar_w;
        if (bar_w > 0) {
            const frac = item.probability orelse (item.score / @max(0.001, d.candidates[0].score));
            try w.progressBar(c, rect(bar_x, row.y + 11, bar_w, 4), @floatCast(frac), if (i == 0) .accent else .neutral);
        }
        try c.labelWeight(rect(row.x + 42, row.y, @max(0, bar_x - row.x - 52), row.h), m.fallback(item.display_name, item.model), 12.5, if (i == 0) .semibold else .regular, ink, false);
    }
}

fn paintFooter(f: *m.Frame, inner: w.Rect, st: Status, provider: m.Str, model: m.Str, codex: bool) !void {
    const c = f.c;
    const s = f.s;
    const hint = if (m.equal(st.decision, "partial"))
        s.local("Confidence requires three valid samples. Only the ranking is shown.", "有效样本不足三份，仅显示排名，无法计算置信度。")
    else if (m.equal(st.decision, "scored") and st.probability == null)
        s.local("Calibration unavailable. Only the ranking is shown.", "缺少匹配的校准数据，仅显示排名，无法计算置信度。")
    else if (st.reference_models > 0) blk: {
        if (s.language() == .en) break :blk try f.fmt("Dubias compares {d} reference models. Results are estimates.", .{st.reference_models});
        break :blk try f.fmt("Dubias 比对 {d} 个参考模型，结果仅供参考。", .{st.reference_models});
    } else s.local("Dubias ranks models in its reference bank only.", "Dubias 仅比对参考库中已收录的模型。");
    try c.labelStyled(rect(inner.x, inner.bottom() - footer_h, inner.w, 20), hint, .{ .px = 11.5, .tnum = true, .color = c.palette.text_subtle });
    const height = w.ControlMetrics.regular;
    const area = rect(inner.x, inner.bottom() - height, inner.w, height);
    const left = l.column(area, 0, 2, 8);
    const right = l.column(area, 1, 2, 8);
    const running = st.isRunning();
    if (running and try l.glassButton(c, m.id("fingerprint.cancel"), left, s.local("Cancel detection", "取消检测"), null, st.job_id.len > 0))
        try f.emit(.{ .provider_fingerprint_cancel = st.job_id });
    const close = if (running) s.local("Hide", "隐藏") else s.local("Close", "关闭");
    if (if (running) try l.accentButton(c, m.id("fingerprint.close"), right, close, null, true) else try l.glassButton(c, m.id("fingerprint.close"), left, close, null, true)) {
        s.fingerprint_open = false;
        c.requestFrame();
    }
    if (!running and try l.accentButton(c, m.id("fingerprint.rerun"), right, s.local("Run again", "重新检测"), .radar, model.len > 0)) {
        s.fingerprint_scroll = .{};
        try f.emit(.{ .provider_fingerprint_start = .{
            .provider = if (codex) .{ .id = "codex_oauth" } else findProviderConfig(s, provider),
            .model = model,
            .effort = s.fingerprintEffort(),
            .codex_oauth = codex,
            .rerun = true,
        } });
    }
}

test "fingerprint modal renders scored results at 0 FPS rest and handles cancel/rerun within bounds" {
    const t = std.testing;
    const Host = struct {
        state: m.SettingsState,
        started: usize = 0,
        cancelled: usize = 0,

        fn draw(c: *w.UiContext, view: w.Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var frame = m.Frame{ .c = c, .s = &self.state };
            const old_ud = c.user_data;
            c.user_data = &frame;
            defer c.user_data = old_ud;
            try paintModal(c, view, &self.state);
            for (frame.actions.items) |act| switch (act) {
                .provider_fingerprint_start => |req| {
                    try t.expect(req.rerun);
                    self.started += 1;
                },
                .provider_fingerprint_cancel => self.cancelled += 1,
                else => {},
            };
        }

        fn region(c: *w.UiContext, key: u64) ?w.Rect {
            for (c.layout.regions.items) |reg| if (reg.id == key) return reg.rect;
            return null;
        }
    };

    const samples = [_]pcol.ProviderFingerprintSample{
        .{ .index = 0, .state = "complete", .count = 300, .expected_count = 300, .first_byte_ms = 410, .response_model = "gpt-5.4" },
        .{ .index = 1, .state = "truncated", .count = 296, .expected_count = 296, .first_byte_ms = 395, .response_model = "gpt-5.4" },
        .{ .index = 2, .state = "complete", .count = 312, .expected_count = 312, .first_byte_ms = 402, .response_model = "gpt-5.4" },
    };
    const candidates = [_]pcol.ProviderFingerprintCandidate{
        .{ .model = "gpt-5.4", .display_name = "gpt-5.4", .family = "gpt", .family_name = "GPT", .score = 3.41, .probability = 0.94 },
        .{ .model = "gpt-5.3", .display_name = "gpt-5.3", .family = "gpt", .family_name = "GPT", .score = 1.98, .probability = 0.04 },
    };

    for ([_][2]u32{ .{ 740, 560 }, .{ 1180, 820 } }) |sz| {
        const tester = try ui.tester.Tester.init(t.allocator, sz[0], sz[1], false);
        defer tester.deinit();
        tester.ctx.scheduler.reduce_motion = true;

        var host = Host{ .state = m.SettingsState.init(t.allocator) };
        defer host.state.deinit();
        var jobs: m.FingerprintJob.Map = .empty;
        defer jobs.deinit(t.allocator);
        host.state.data.fingerprint_jobs = &jobs;
        host.state.setFingerprintTarget("custom-openai", "gpt-5.4", "low", false);
        host.state.fingerprint_open = true;
        const scored = (try jobs.getOrPut(t.allocator, host.state.fingerprint_target)).value_ptr;
        scored.* = .{};
        scored.status = .{
            .job_id = "fp_test",
            .phase = "done",
            .provider_id = "custom-openai",
            .model = "gpt-5.4",
            .api = "responses",
            .reference_models = 90,
            .samples = &samples,
            .decision = "scored",
            .prediction = "gpt-5.4",
            .prediction_name = "gpt-5.4",
            .family_prediction = "gpt",
            .family_prediction_name = "GPT",
            .ranking_score = 3.41,
            .probability = 0.94,
            .candidates = &candidates,
        };

        tester.setView(Host.draw, &host);
        try tester.frame();
        // 0 FPS at rest when completed!
        try t.expectEqual(@as(u32, 0), tester.ctx.animationRate());

        const rerun = Host.region(tester.ctx, m.id("fingerprint.rerun")) orelse return error.MissingRerunButton;
        try t.expect(rerun.x >= 0 and rerun.y >= 0 and rerun.right() <= @as(f32, @floatFromInt(sz[0])) and rerun.bottom() <= @as(f32, @floatFromInt(sz[1])));
        try tester.click(rerun.x + rerun.w * 0.5, rerun.y + rerun.h * 0.5);
        try tester.frame();
        try t.expectEqual(@as(usize, 1), host.started);

        // Running state exposes cancel button.
        scored.status.phase = "sampling";
        try tester.frame();
        const cancel = Host.region(tester.ctx, m.id("fingerprint.cancel")) orelse return error.MissingCancelButton;
        try tester.click(cancel.x + cancel.w * 0.5, cancel.y + cancel.h * 0.5);
        try tester.frame();
        try t.expectEqual(@as(usize, 1), host.cancelled);

        // A mixed preview must not reserve five empty result rows. A
        // repeated failure is explained once, in the selected language.
        const problem = "The server did not return valid JSON or SSE.";
        const mixed = [_]Sample{
            .{ .index = 0, .state = "waiting", .expected_count = 314 },
            .{ .index = 1, .state = "failed", .expected_count = 321, .@"error" = problem },
            .{ .index = 2, .state = "failed", .expected_count = 317, .@"error" = problem },
        };
        host.state.setFingerprintTarget("codex_oauth", "gpt-6.3-astra", "", true);
        const current = (try jobs.getOrPut(t.allocator, host.state.fingerprint_target)).value_ptr;
        current.* = .{};
        current.status = .{
            .job_id = "fp_mixed",
            .phase = "sampling",
            .provider_id = "codex_oauth",
            .model = "gpt-6.3-astra",
            .api = "responses",
            .reference_models = 90,
            .samples = &mixed,
        };
        host.state.prefs.Language = if (sz[0] == 740) "zh-Hans" else "en";
        try tester.moveMouse(5, 5);
        for (std.enums.values(ui.theme.Preset)) |preset| {
            for ([_]bool{ false, true }) |dark| {
                tester.ctx.palette = ui.theme.palette(preset, dark);
                try tester.advance(300);
                const msg = try notice(t.allocator, &host.state, current.status);
                try t.expectEqualStrings(issueText(&host.state, problem), msg);
                if (sz[0] == 740) try t.expect(std.mem.indexOf(u8, msg, "响应") != null);
                const body = Host.region(tester.ctx, m.id("fingerprint.body")) orelse return error.MissingBody;
                const hide = Host.region(tester.ctx, m.id("fingerprint.close")) orelse return error.MissingHide;
                const stop = Host.region(tester.ctx, m.id("fingerprint.cancel")) orelse return error.MissingCancel;
                try t.expect(body.h < 180 and body.bottom() <= hide.y);
                try t.expect(hide.h == 32 and stop.h == 32 and hide.x - stop.right() == 8);
                try t.expect(host.state.fingerprint_scroll.offset == 0);
            }
        }
        // Long upstream diagnostics scroll independently of the actions.
        var errors = mixed;
        errors[0].state = "failed";
        errors[0].@"error" = comptime blk: {
            var lines: m.Str = "";
            for (0..36) |_| lines = lines ++ "Check the selected provider.\n";
            break :blk lines;
        };
        current.status.phase = "failed";
        current.status.samples = &errors;
        try tester.advance(300);
        const view = Host.region(tester.ctx, m.id("fingerprint.body")).?;
        const close = Host.region(tester.ctx, m.id("fingerprint.close")).?;
        try t.expect(host.state.fingerprint_scroll.height > view.h);
        try tester.trackpad(view.x + 30, view.y + 30, 90);
        try tester.advance(16);
        try t.expect(host.state.fingerprint_scroll.offset > 0);
        try t.expectEqual(close, Host.region(tester.ctx, m.id("fingerprint.close")).?);
        current.status.phase = "sampling";
        current.status.samples = &mixed;
        try tester.advance(16);
        try t.expectEqual(0, host.state.fingerprint_scroll.offset);
        const hide = Host.region(tester.ctx, m.id("fingerprint.close")).?;
        try tester.click(hide.x + 12, hide.y + 16);
        try tester.frame();
        try t.expect(!host.state.fingerprint_open);
        try t.expectEqual(@as(usize, 1), host.cancelled);
        // Reopen through the very same action as the model card.
        var frame = m.Frame{ .c = tester.ctx, .s = &host.state };
        const req = m.ProviderFingerprintRequest{ .provider = .{ .id = "codex_oauth" }, .model = "gpt-6.3-astra", .codex_oauth = true };
        try open(&frame, req);
        try t.expect(host.state.fingerprint_open);
        try t.expectEqual(1, frame.actions.items.len);
        try t.expectEqualStrings("fp_mixed", frame.actions.items[0].provider_fingerprint_status);
        try t.expectEqual(314, host.state.fingerprintStatus().?.samples.?[0].expected_count);
        frame.actions.clearRetainingCapacity();
        for ([_]m.Str{ "done", "failed", "cancelled" }) |phase| {
            current.status.phase = phase;
            try open(&frame, req);
            try t.expectEqual(0, frame.actions.items.len);
            try t.expectEqualStrings(phase, host.state.fingerprintStatus().?.phase);
        }
        current.status = .{ .phase = "loading_data" };
        try open(&frame, req);
        try t.expectEqual(0, frame.actions.items.len);
        var other = req;
        other.effort = "high";
        try open(&frame, other);
        try t.expectEqual(1, frame.actions.items.len);
        try t.expectEqualStrings("high", frame.actions.items[0].provider_fingerprint_start.effort);
        try t.expect(host.state.fingerprintStatus() == null);
        try open(&frame, req);
        try t.expectEqual(1, frame.actions.items.len);
        try t.expectEqualStrings("loading_data", host.state.fingerprintStatus().?.phase);
    }
}
