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

fn phaseLabel(s: *const m.SettingsState, phase: m.Str) m.Str {
    if (m.equal(phase, "loading_data")) return s.local("Loading reference bank", "正在加载参考库");
    if (m.equal(phase, "sampling")) return s.local("Sampling model", "正在采样检测");
    if (m.equal(phase, "done")) return s.local("Completed", "检测完成");
    if (m.equal(phase, "cancelled")) return s.local("Cancelled", "已取消");
    if (m.equal(phase, "failed")) return s.local("Failed", "检测失败");
    return s.local("Ready", "就绪");
}

fn sampleStateLabel(s: *const m.SettingsState, state: m.Str) m.Str {
    if (m.equal(state, "queued")) return s.local("Queued", "排队中");
    if (m.equal(state, "waiting")) return s.local("Waiting", "等待首字节");
    if (m.equal(state, "streaming")) return s.local("Streaming", "接收中");
    if (m.equal(state, "complete")) return s.local("Complete", "已完成");
    if (m.equal(state, "truncated")) return s.local("Complete", "已截断完成");
    if (m.equal(state, "cancelled")) return s.local("Cancelled", "已取消");
    if (m.equal(state, "failed")) return s.local("Failed", "失败");
    return state;
}

fn stateColor(pal: ui.theme.Palette, state: m.Str) w.Color {
    if (m.equal(state, "complete") or m.equal(state, "truncated") or m.equal(state, "done")) return pal.success;
    if (m.equal(state, "failed")) return pal.danger;
    if (m.equal(state, "cancelled")) return pal.warning;
    if (m.equal(state, "streaming") or m.equal(state, "waiting") or m.equal(state, "sampling") or m.equal(state, "loading_data")) return pal.accent;
    return pal.text_subtle;
}

fn findProviderConfig(s: *const m.SettingsState, provider_id: m.Str) pcol.ProviderConfig {
    if (s.data.settings.model_providers) |list| {
        for (list) |prov| {
            if (std.ascii.eqlIgnoreCase(prov.id, provider_id)) return prov;
        }
    }
    return .{ .id = provider_id };
}

fn paintProgressBar(c: *w.UiContext, r: w.Rect, frac: f32, col: w.Color) !void {
    const pal = c.palette;
    const clamped = std.math.clamp(frac, 0.0, 1.0);
    const rad = r.h * 0.5;
    try c.border(r, rad, ui.theme.surfaceFor(pal, .inset), pal.border_subtle, 1 / c.scale);
    if (clamped > 0.005) {
        const fw = @max(r.h, r.w * clamped);
        try c.box(rect(r.x, r.y, @min(r.w, fw), r.h), rad, col);
    }
}

pub fn paintModal(c: *w.UiContext, viewport: w.Rect, s: *m.SettingsState) !void {
    const mw = @min(@as(f32, 548), viewport.w - 24);
    const mh = @min(@as(f32, 536), viewport.h - 24);
    const modal_r = l.centered(viewport, mw, mh);
    const res = try w.glassModal(c, viewport, modal_r, .{
        .id = m.id("provider.fingerprint.modal"),
        .open = &s.fingerprint_open,
        .radius = 14,
        .dialog_material = true,
        .content = modalContent,
    });
    if (res.dismissed) s.fingerprint_open = false;
}

fn modalContent(c: *w.UiContext, r: w.Rect) !void {
    const f = m.Frame.get(c);
    const s = f.s;
    const pal = c.palette;
    const inner = r.inset(.all(20));

    const st = s.data.fingerprint orelse pcol.ProviderFingerprintStatus{};
    const target_provider = m.fallback(s.fingerprintProviderId(), st.provider_id);
    const target_model = m.fallback(s.fingerprintModel(), st.model);
    const running = st.isRunning();

    // 1. Header: icon tile + title + phase pill + model/protocol subtitle
    const badge = rect(inner.x, inner.y, 30, 30);
    const head_col = if (m.equal(st.phase, "failed")) pal.danger else if (m.equal(st.phase, "done") and st.prediction.len > 0) pal.success else pal.accent;
    try c.border(badge, 8, alpha(head_col, if (pal.dark) 0.18 else 0.12), alpha(head_col, 0.32), 1 / c.scale);
    if (running) {
        try l.loadingIcon(c, .loader_circle, l.centered(badge, 15, 15), head_col);
    } else {
        try c.icon(.radar, l.centered(badge, 15, 15), head_col);
    }

    const phase_txt = phaseLabel(s, st.phase);
    const phase_w = (try textWidth(c, phase_txt, 11, .medium)) + 16;
    const phase_r = rect(inner.right() - phase_w, inner.y + 4, phase_w, 22);
    const phase_col = stateColor(pal, st.phase);
    try c.border(phase_r, 11, alpha(phase_col, if (pal.dark) 0.16 else 0.11), alpha(phase_col, 0.32), 1 / c.scale);
    try c.labelWeight(phase_r, phase_txt, 11, .medium, phase_col, true);

    const tx = badge.right() + 10;
    const tw = @max(@as(f32, 40), phase_r.x - tx - 8);
    try c.labelWeight(rect(tx, inner.y, tw, 18), s.local("Model Fingerprint Detection", "模型指纹检测"), 15, w.numericWeight(640), pal.text, false);

    const prov_label = if (s.fingerprint_codex_oauth or m.equal(target_provider, "codex_oauth"))
        s.local("Codex OAuth", "Codex OAuth")
    else
        m.fallback(target_provider, "Custom");
    const sub_txt = if (st.api.len > 0 and st.reference_models > 0)
        try f.fmt("{s} · {s} · {s} · {d} {s}", .{ prov_label, target_model, st.api, st.reference_models, s.local("refs", "参考模型") })
    else if (st.api.len > 0)
        try f.fmt("{s} · {s} · {s}", .{ prov_label, target_model, st.api })
    else
        try f.fmt("{s} · {s}", .{ prov_label, target_model });
    try c.labelStyled(rect(tx, inner.y + 18, tw, 15), sub_txt, .{ .px = 11, .mono = true, .color = pal.text_subtle });

    var y = inner.y + 42;
    try c.divider(rect(inner.x, y, inner.w, 1 / c.scale));
    y += 10;

    // Reserve footer space (actions + disclaimer)
    const footer_h: f32 = 54;
    const body_bottom = inner.bottom() - footer_h;

    // 2. Reference bank download progress (when loading_data)
    if (m.equal(st.phase, "loading_data")) {
        const dl_card = rect(inner.x, y, inner.w, 54);
        try c.border(dl_card, 10, ui.theme.surfaceFor(pal, .inset), pal.border_subtle, 1 / c.scale);
        const dl_in = dl_card.inset(.{ .left = 12, .right = 12, .top = 10, .bottom = 10 });
        const dl_msg = if (st.total_bytes > 0) blk: {
            const done_mb = @as(f64, @floatFromInt(st.downloaded_bytes)) / (1024.0 * 1024.0);
            const tot_mb = @as(f64, @floatFromInt(st.total_bytes)) / (1024.0 * 1024.0);
            break :blk try f.fmt("{s}  {d:.1} / {d:.1} MB", .{ s.local("Downloading Dubias reference bank…", "正在下载 Dubias 参考库…"), done_mb, tot_mb });
        } else s.local("Loading Dubias reference bank…", "正在加载 Dubias 参考库…");
        try c.labelStyled(rect(dl_in.x, dl_in.y, dl_in.w, 16), dl_msg, .{ .px = 11.5, .mono = true, .color = pal.text_muted });
        const frac: f32 = if (st.total_bytes > 0)
            @floatCast(@as(f64, @floatFromInt(st.downloaded_bytes)) / @as(f64, @floatFromInt(st.total_bytes)))
        else
            0.15;
        try paintProgressBar(c, rect(dl_in.x, dl_in.y + 22, dl_in.w, 6), frac, pal.accent);
        y = dl_card.bottom() + 10;
    }

    // 3. Samples progress strip (up to 3 rows)
    const samples = st.samples orelse &.{};
    if (samples.len > 0 and y + 22 < body_bottom) {
        const row_h: f32 = 28;
        const block_h = @as(f32, @floatFromInt(samples.len)) * row_h + 12;
        const scard = rect(inner.x, y, inner.w, block_h);
        try c.border(scard, 10, ui.theme.surfaceFor(pal, .inset), pal.border_subtle, 1 / c.scale);
        var sy = scard.y + 6;
        for (samples) |smp| {
            const sr = rect(scard.x + 10, sy, scard.w - 20, row_h);
            const idx_lbl = try f.fmt("#{d}", .{smp.index + 1});
            try c.labelStyled(rect(sr.x, sr.y, 24, sr.h), idx_lbl, .{ .px = 11, .mono = true, .weight = .semibold, .color = pal.text_subtle });

            const s_txt = sampleStateLabel(s, smp.state);
            const s_col = stateColor(pal, smp.state);
            const s_w = @max(@as(f32, 62), (try textWidth(c, s_txt, 10.5, .medium)) + 12);
            const s_pill = rect(sr.x + 26, sr.y + 4, s_w, 20);
            try c.border(s_pill, 6, alpha(s_col, if (pal.dark) 0.14 else 0.10), alpha(s_col, 0.28), 1 / c.scale);
            try c.labelWeight(s_pill, s_txt, 10.5, .medium, s_col, true);

            // Right side: TTFT + count/expected
            const count_txt = if (smp.expected_count > 0)
                try f.fmt("{d}/{d}", .{ smp.count, smp.expected_count })
            else
                try f.fmt("{d}", .{smp.count});
            const meta_txt = if (smp.first_byte_ms) |ttft|
                try f.fmt("{s} · {d}ms", .{ count_txt, ttft })
            else
                count_txt;
            const meta_w = @max(@as(f32, 76), (try textWidth(c, meta_txt, 10.5, .medium)) + 8);
            try c.labelStyled(rect(sr.right() - meta_w, sr.y, meta_w, sr.h), meta_txt, .{
                .px = 10.5,
                .mono = true,
                .color = pal.text_muted,
                .align_x = .right,
            });

            // Center: progress bar or error / response_model
            const mid_x = s_pill.right() + 10;
            const mid_w = @max(@as(f32, 40), sr.right() - meta_w - 8 - mid_x);
            if (smp.@"error".len > 0) {
                try c.label(rect(mid_x, sr.y, mid_w, sr.h), smp.@"error", 11, pal.danger, false);
            } else {
                const frac: f32 = if (smp.expected_count > 0)
                    @floatCast(@as(f64, @floatFromInt(smp.count)) / @as(f64, @floatFromInt(smp.expected_count)))
                else if (m.equal(smp.state, "complete") or m.equal(smp.state, "truncated"))
                    1.0
                else
                    0.0;
                if (smp.response_model.len > 0) {
                    const rm_y = sr.y + 2;
                    const mismatch = target_model.len > 0 and !std.ascii.eqlIgnoreCase(smp.response_model, target_model) and std.ascii.findIgnoreCase(smp.response_model, target_model) == null;
                    try c.labelStyled(rect(mid_x, rm_y, mid_w, 13), smp.response_model, .{
                        .px = 10,
                        .mono = true,
                        .color = if (mismatch) pal.warning else pal.text_subtle,
                    });
                    try paintProgressBar(c, rect(mid_x, sr.y + 18, mid_w, 5), frac, s_col);
                } else {
                    try paintProgressBar(c, rect(mid_x, sr.y + 11, mid_w, 6), frac, s_col);
                }
            }
            sy += row_h;
        }
        y = scard.bottom() + 10;
    }

    // 4. Verdict & Top Candidates
    const has_ranking = st.prediction.len > 0 and (m.equal(st.decision, "scored") or m.equal(st.decision, "partial"));
    if (has_ranking and y + 60 < body_bottom) {
        const vcard = rect(inner.x, y, inner.w, 66);
        const v_col = if (m.equal(st.decision, "scored")) pal.success else pal.warning;
        try c.border(vcard, 11, alpha(v_col, if (pal.dark) 0.12 else 0.08), alpha(v_col, 0.34), 1 / c.scale);

        const icon_tile = rect(vcard.x + 12, vcard.y + 12, 34, 34);
        try c.border(icon_tile, 9, if (pal.dark) alpha(ui.theme.hex(0xffffff), 0.08) else alpha(ui.theme.hex(0xffffff), 0.85), pal.border_subtle, 1 / c.scale);
        const slug = rich.ai_logo.catalogModelBrandSlug(st.family_prediction, st.prediction, st.prediction_name);
        try c.brandSlug(slug, l.centered(icon_tile, 18, 18), null);

        const metric_txt = if (st.probability) |prob|
            try f.fmt("{d:.1}%", .{prob * 100.0})
        else if (st.ranking_score) |sc|
            try f.fmt("{d:.2}", .{sc})
        else
            "";
        const mw_val = if (metric_txt.len > 0) (try textWidth(c, metric_txt, 17, .semibold)) + 12 else 0;
        if (metric_txt.len > 0) {
            try c.labelStyled(rect(vcard.right() - mw_val - 12, vcard.y + 10, mw_val, 22), metric_txt, .{
                .px = 17,
                .mono = true,
                .weight = .semibold,
                .color = v_col,
                .align_x = .right,
            });
            const sub_metric = if (st.probability != null) s.local("Confidence", "置信度") else s.local("Partial", "部分样本");
            try c.labelStyled(rect(vcard.right() - mw_val - 12, vcard.y + 32, mw_val, 14), sub_metric, .{
                .px = 10,
                .color = pal.text_subtle,
                .align_x = .right,
            });
        }

        const vx = icon_tile.right() + 10;
        const vw = @max(@as(f32, 40), vcard.right() - mw_val - 20 - vx);
        const pred_title = try f.fmt("{s}  ({s})", .{ m.fallback(st.prediction_name, st.prediction), m.fallback(st.family_prediction_name, st.family_prediction) });
        try c.labelWeight(rect(vx, vcard.y + 10, vw, 19), pred_title, 14, .semibold, pal.text, false);
        const ev_line = if (st.evidence_reason.len > 0) st.evidence_reason else s.local("Closest match in reference bank.", "参考库中最接近的候选模型。");
        try c.label(rect(vx, vcard.y + 31, vw, 26), ev_line, 11, pal.text_muted, false);
        y = vcard.bottom() + 10;

        // Top 5 candidates list
        const cands = st.candidates orelse &.{};
        if (cands.len > 0 and y + 26 < body_bottom) {
            try c.labelWeight(rect(inner.x, y, inner.w, 16), s.local("Top Reference Matches", "候选模型排名"), 11.5, .semibold, pal.text_muted, false);
            y += 20;
            const max_rows = @min(@as(usize, 5), cands.len);
            const top_score = @max(@as(f64, 0.001), cands[0].score);
            for (cands[0..max_rows], 0..) |cand, ci| {
                if (y + 24 > body_bottom) break;
                const cr = rect(inner.x, y, inner.w, 24);
                const rank_txt = try f.fmt("{d}.", .{ci + 1});
                try c.labelStyled(rect(cr.x, cr.y, 18, cr.h), rank_txt, .{ .px = 11, .mono = true, .color = pal.text_subtle });

                const cslug = rich.ai_logo.catalogModelBrandSlug(cand.family, cand.model, cand.display_name);
                try c.brandSlug(cslug, rect(cr.x + 20, cr.y + 5, 14, 14), null);

                const score_txt = if (cand.probability) |prob|
                    try f.fmt("{d:.2} · {d:.1}%", .{ cand.score, prob * 100.0 })
                else
                    try f.fmt("{d:.2}", .{cand.score});
                const sw = @max(@as(f32, 86), (try textWidth(c, score_txt, 11, .medium)) + 6);
                try c.labelStyled(rect(cr.right() - sw, cr.y, sw, cr.h), score_txt, .{
                    .px = 11,
                    .mono = true,
                    .color = if (ci == 0) pal.text else pal.text_muted,
                    .align_x = .right,
                });

                const bar_w: f32 = 74;
                const bar_x = cr.right() - sw - bar_w - 10;
                const bar_frac: f32 = if (cand.probability) |prob|
                    @floatCast(prob)
                else
                    @floatCast(std.math.clamp(cand.score / top_score, 0.05, 1.0));
                try paintProgressBar(c, rect(bar_x, cr.y + 9, bar_w, 6), bar_frac, if (ci == 0) v_col else pal.accent);

                const name_x = cr.x + 40;
                const name_w = @max(@as(f32, 40), bar_x - name_x - 8);
                try c.labelWeight(rect(name_x, cr.y, name_w, cr.h), m.fallback(cand.display_name, cand.model), 12, if (ci == 0) .semibold else .regular, if (ci == 0) pal.text else pal.text_muted, false);
                y += 26;
            }
        }
    } else if (st.@"error".len > 0 or m.equal(st.decision, "not_model") or m.equal(st.decision, "unscorable")) {
        const msg = m.fallback(st.@"error", m.fallback(st.evidence_reason, s.local("Could not score model replies.", "未能完成指纹评分。")));
        const tone = if (m.equal(st.phase, "cancelled") or m.equal(st.decision, "not_model") or m.equal(st.decision, "unscorable")) pal.warning else pal.danger;
        const box_r = rect(inner.x, y, inner.w, @min(@as(f32, 76), @max(@as(f32, 44), body_bottom - y - 4)));
        try c.border(box_r, 10, alpha(tone, if (pal.dark) 0.14 else 0.09), alpha(tone, 0.34), 1 / c.scale);
        try c.label(box_r.inset(.{ .left = 12, .right = 12, .top = 10, .bottom = 10 }), msg, 11.5, tone, false);
    }

    // 5. Footer disclaimer + action buttons
    const disc_y = inner.bottom() - footer_h + 2;
    try c.label(
        rect(inner.x, disc_y, inner.w, 16),
        s.local("Dubias ranks only known reference models; verify across multiple rounds.", "Dubias 仅在参考库已收录模型内排名，仅供参考，建议多轮复测。"),
        10.5,
        pal.text_subtle,
        false,
    );

    const btn_h = w.ControlMetrics.regular;
    const actions_r = rect(inner.x, inner.bottom() - btn_h, inner.w, btn_h);
    if (running) {
        if (try l.dangerGlassButton(c, m.id("fingerprint.cancel"), l.column(actions_r, 0, 2, 8), s.local("Cancel detection", "取消检测"), .x, true)) {
            try f.emit(.{ .provider_fingerprint_cancel = st.job_id });
        }
        if (try l.glassButton(c, m.id("fingerprint.close"), l.column(actions_r, 1, 2, 8), s.local("Hide", "隐藏"), null, true)) {
            s.fingerprint_open = false;
            c.requestFrame();
        }
    } else {
        const can_rerun = target_model.len > 0;
        if (try l.accentButton(c, m.id("fingerprint.rerun"), l.column(actions_r, 0, 2, 8), s.local("Run again", "再测一轮"), .radar, can_rerun)) {
            const cfg: pcol.ProviderConfig = if (s.fingerprint_codex_oauth)
                .{ .id = "codex_oauth" }
            else
                findProviderConfig(s, target_provider);
            try f.emit(.{ .provider_fingerprint_start = .{
                .provider = cfg,
                .model = target_model,
                .effort = s.fingerprintEffort(),
                .codex_oauth = s.fingerprint_codex_oauth,
            } });
        }
        if (try l.glassButton(c, m.id("fingerprint.close"), l.column(actions_r, 1, 2, 8), s.local("Close", "关闭"), null, true)) {
            s.fingerprint_open = false;
            c.requestFrame();
        }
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
                .provider_fingerprint_start => self.started += 1,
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
        host.state.setFingerprintTarget("custom-openai", "gpt-5.4", "low", false);
        host.state.fingerprint_open = true;
        host.state.data.fingerprint = .{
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
        host.state.data.fingerprint.?.phase = "sampling";
        try tester.frame();
        const cancel = Host.region(tester.ctx, m.id("fingerprint.cancel")) orelse return error.MissingCancelButton;
        try tester.click(cancel.x + cancel.w * 0.5, cancel.y + cancel.h * 0.5);
        try tester.frame();
        try t.expectEqual(@as(usize, 1), host.cancelled);
    }
}
