const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const l = @import("controls.zig");
const g = @import("tabs_general.zig");
const pcol = m.protocol;
const Pane = l.Pane;
const rect = w.rect;
const id = m.id;

fn compatTone(rep: pcol.PiCompatReport) w.Tone {
    if (rep.hard_blocked or std.ascii.eqlIgnoreCase(rep.level, "blocked")) return .danger;
    if (std.ascii.eqlIgnoreCase(rep.level, "partial") or std.ascii.eqlIgnoreCase(rep.level, "warn")) return .warning;
    if (std.ascii.eqlIgnoreCase(rep.level, "compatible") or std.ascii.eqlIgnoreCase(rep.level, "ok")) return .success;
    return .neutral;
}

fn compatPanel(p: *Pane, target: m.Str, rep: pcol.PiCompatReport) !void {
    const f = p.f;
    const s = f.s;
    const issues = rep.issues orelse &.{};
    const summary = m.fallback(s.local(rep.summary, m.fallback(rep.summary_zh, rep.summary)), rep.level);
    const header = try f.fmt("{s}: {s} ({d} {s})", .{
        m.fallback(target, "Pi Package"),
        m.fallback(summary, s.local("Checked", "已检测")),
        issues.len,
        s.local("issues", "项提示"),
    });
    try l.banner(p, header, compatTone(rep));
    for (issues[0..@min(issues.len, 6)]) |iss| {
        const title = s.local(iss.title, m.fallback(iss.title_zh, iss.title));
        const detail = s.local(iss.detail, m.fallback(iss.detail_zh, iss.detail));
        try l.wrapNote(p, try f.fmt("[{s}] {s}: {s}", .{ m.fallback(iss.severity, "info"), title, detail }), if (m.equal(iss.severity, "error")) f.c.palette.danger else f.c.palette.text_muted);
    }
}

fn runtimeHas(list: ?[]const m.Str, rid: m.Str) bool {
    const items = list orelse return true;
    if (items.len == 0) return true;
    for (items) |raw| if (m.equal(pcol.canonicalRuntimeId(raw), rid)) return true;
    return false;
}

fn toggleRuntimeList(c: *w.UiContext, current: ?[]const m.Str, rid: m.Str) ![]const m.Str {
    var out: std.ArrayList(m.Str) = .empty;
    const cur = current orelse &.{};
    if (cur.len == 0) {
        for (g.runtime_ids) |other| if (!m.equal(other, rid)) try out.append(c.temp(), other);
        return out.items;
    }
    var removed = false;
    for (cur) |raw| {
        if (m.equal(pcol.canonicalRuntimeId(raw), rid)) {
            removed = true;
            continue;
        }
        try out.append(c.temp(), raw);
    }
    if (!removed) try out.append(c.temp(), rid);
    return out.items;
}

fn cloneOverridesWithToggle(c: *w.UiContext, src: ?pcol.Map(pcol.ExtensionOverride), key: m.Str, disabled: ?bool, runtimes: ?[]const m.Str) !pcol.Map(pcol.ExtensionOverride) {
    var next = pcol.Map(pcol.ExtensionOverride){};
    if (src) |existing| {
        var it = existing.map.iterator();
        while (it.next()) |entry| try next.map.put(c.temp(), entry.key_ptr.*, entry.value_ptr.*);
    }
    var ov = next.map.get(key) orelse pcol.ExtensionOverride{};
    if (disabled) |d| ov.disabled = d;
    if (runtimes) |rts| ov.runtimes = rts;
    try next.map.put(c.temp(), key, ov);
    return next;
}

fn runtimeScopeChips(p: *Pane, base_key: u64, current: ?[]const m.Str) !?[]const m.Str {
    const c = p.f.c;
    const r = p.row(24);
    if (r.intersect(p.view).isEmpty()) return null;
    var x = r.x;
    for (g.runtime_ids, g.runtime_names, 0..) |rid, name, i| {
        const on = runtimeHas(current, rid);
        const bw = @min(r.right() - x, try l.buttonWidth(c, name, null) - 10);
        if (bw < 28) break;
        const chip = rect(x, r.y, bw, 22);
        x += bw + 4;
        const act = try c.control(w.childId(base_key, 100 + i), chip, true);
        try w.badge(c, chip, name, if (on) .accent else .neutral);
        if (act.clicked) return try toggleRuntimeList(c, current, rid);
    }
    return null;
}

fn parseEnvLines(c: *w.UiContext, raw: m.Str) !?pcol.Map(m.Str) {
    var map = pcol.Map(m.Str){};
    var lines = std.mem.tokenizeAny(u8, raw, "\r\n");
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        if (std.mem.indexOfScalar(u8, trimmed, '=')) |eq| {
            const k = std.mem.trim(u8, trimmed[0..eq], " \t");
            const v = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
            if (k.len > 0) try map.map.put(c.temp(), k, v);
        }
    }
    return if (map.map.count() > 0) map else null;
}

fn parseArgsTokens(c: *w.UiContext, raw: m.Str) ![]const m.Str {
    var out: std.ArrayList(m.Str) = .empty;
    var it = std.mem.tokenizeAny(u8, raw, " \t\r\n");
    while (it.next()) |tok| try out.append(c.temp(), tok);
    return out.items;
}

fn rightAccentButton(c: *w.UiContext, key: u64, area: w.Rect, label: m.Str, icon: ?w.IconId, enabled: bool) !bool {
    const bw = @min(area.w, try l.buttonWidth(c, label, icon));
    return l.accentButton(c, key, rect(area.right() - bw, area.y + (area.h - 28) / 2, bw, 28), label, icon, enabled);
}

fn mcpSection(p: *Pane, data: *const pcol.ExtensionsState) !usize {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const bar = p.row(30);
    if (!bar.intersect(p.view).isEmpty()) {
        const add_lbl = s.local("Add MCP server", "添加 MCP 服务器");
        const aw = @min(bar.w * 0.55, try l.buttonWidth(c, add_lbl, .plus));
        if (try l.accentButton(c, id("ext.mcp.add"), rect(bar.x, bar.y + 1, aw, 28), add_lbl, .plus, true)) {
            s.ext_mcp_form_open = !s.ext_mcp_form_open;
            s.ext_mcp_edit_key = null;
            s.ext_mcp_import_open = false;
            c.requestFrame();
        }
        const imp_lbl = s.local("Import JSON", "导入 JSON");
        const iw = @min(bar.w - aw - 8, try l.buttonWidth(c, imp_lbl, .upload));
        if (iw > 36 and try l.glassButton(c, id("ext.mcp.import.toggle"), rect(bar.x + aw + 8, bar.y + 1, iw, 28), imp_lbl, .upload, true)) {
            s.ext_mcp_import_open = !s.ext_mcp_import_open;
            s.ext_mcp_form_open = false;
            c.requestFrame();
        }
    }

    if (s.ext_mcp_import_open) {
        const json_ed = try s.editor(id("ext.mcp.json"), "", true);
        _ = try w.textArea(c, id("ext.mcp.json"), p.row(84), json_ed, .{ .placeholder = "{\"mcpServers\": { ... }}" });
        const ir = p.row(30);
        const trimmed = std.mem.trim(u8, json_ed.text(), " \t\r\n");
        if (!ir.intersect(p.view).isEmpty() and try rightAccentButton(c, id("ext.mcp.import.run"), ir, s.local("Import MCP JSON", "导入 MCP JSON"), .upload, trimmed.len > 0)) {
            const dup = try c.temp().dupe(u8, trimmed);
            try json_ed.setText("");
            s.ext_mcp_import_open = false;
            try f.emit(.{ .extension_import_mcp_json = dup });
        }
    }

    if (s.ext_mcp_form_open) {
        const transports = [_]m.Str{ "stdio", "http", "sse" };
        if (try p.segmentAt(id("ext.mcp.transport"), p.row(30), &transports, s.ext_mcp_transport)) |ti| {
            s.ext_mcp_transport = ti;
            c.requestFrame();
        }
        const name_ed = try p.edit(id("ext.mcp.name"), s.local("Server name / ID", "服务器名称 / ID"), "", "filesystem");
        const cmd_ed = if (s.ext_mcp_transport == 0) try p.edit(id("ext.mcp.cmd"), s.local("Command", "命令"), "", "npx") else null;
        const args_ed = if (s.ext_mcp_transport == 0) try p.edit(id("ext.mcp.args"), s.local("Arguments", "参数"), "", "-y @modelcontextprotocol/server-filesystem .") else null;
        const url_ed = if (s.ext_mcp_transport != 0) try p.edit(id("ext.mcp.url"), s.local("Endpoint URL", "服务端 URL"), "", "http://127.0.0.1:8080/mcp") else null;
        const env_ed = try s.editor(id("ext.mcp.env"), "", true);
        _ = try w.textArea(c, id("ext.mcp.env"), p.row(56), env_ed, .{ .placeholder = "KEY=VALUE" });
        const sr = p.row(30);
        const name_trim = std.mem.trim(u8, name_ed.text(), " \t");
        if (!sr.intersect(p.view).isEmpty() and try rightAccentButton(c, id("ext.mcp.save"), sr, s.local("Save MCP server", "保存 MCP 服务器"), .save, name_trim.len > 0)) {
            const cfg = pcol.MCPServerConfig{
                .id = name_trim,
                .name = name_trim,
                .transport = transports[s.ext_mcp_transport],
                .command = if (cmd_ed) |e| std.mem.trim(u8, e.text(), " \t") else "",
                .args = if (args_ed) |e| try parseArgsTokens(c, e.text()) else null,
                .url = if (url_ed) |e| std.mem.trim(u8, e.text(), " \t") else "",
                .env = try parseEnvLines(c, env_ed.text()),
                .enabled = true,
            };
            s.ext_mcp_form_open = false;
            try f.emit(.{ .extension_save_mcp = cfg });
        }
    }

    const mcps = data.mcps orelse &.{};
    const probe_lbl = s.local("Probe", "检测");
    const probe_w = @max(56, try l.buttonWidth(c, probe_lbl, null));
    for (mcps, 0..) |item, idx| {
        const key_h = m.keyed(id("mcp.item"), item.key);
        const title = m.fallback(item.config.name, item.key);
        const desc = m.fallback(item.config.url, item.config.command);
        const has_probe_banner = m.equal(s.data.mcp_probe_key, item.key) and s.data.mcp_probe_status.len > 0;
        const ctrl_w: f32 = 44 + 8 + probe_w + (if (!item.read_only) @as(f32, 6 + 28 + 4 + 28) else 0);
        const row = try p.flatRow(title, desc, ctrl_w, 28, !has_probe_banner and idx + 1 < mcps.len);
        if (!row.intersect(p.view).isEmpty()) {
            var x = row.x;
            if (try p.toggleAt(w.childId(key_h, 0), rect(x, row.y, 44, 28), item.config.enabled)) |on| {
                var next_settings = data.settings;
                next_settings.shared_mcp_overrides = try cloneOverridesWithToggle(c, data.settings.shared_mcp_overrides, item.key, !on, null);
                try f.emit(.{ .extensions_save_settings = next_settings });
            }
            x += 52;
            if (try l.glassButton(c, m.keyed(id("mcp.probe"), item.key), rect(x, row.y, probe_w, 28), probe_lbl, null, true)) {
                try f.emit(.{ .extension_probe = item.key });
            }
            x += probe_w + 6;
            if (!item.read_only) {
                if ((try w.iconButton(c, w.childId(key_h, 1), rect(x, row.y, 28, 28), .pencil, .{})).clicked) {
                    s.ext_mcp_form_open = true;
                    s.ext_mcp_edit_key = key_h;
                    s.ext_mcp_transport = if (m.equal(item.config.transport, "http")) 1 else if (m.equal(item.config.transport, "sse")) 2 else 0;
                    try (try s.editor(id("ext.mcp.name"), "", false)).setText(m.fallback(item.config.name, item.config.id));
                    try (try s.editor(id("ext.mcp.cmd"), "", false)).setText(item.config.command);
                    try (try s.editor(id("ext.mcp.url"), "", false)).setText(item.config.url);
                    c.requestFrame();
                }
                x += 32;
                if ((try w.iconButton(c, w.childId(key_h, 2), rect(x, row.y, 28, 28), .trash, .{})).clicked) {
                    try f.emit(.{ .extension_delete_mcp = m.fallback(item.config.id, item.key) });
                }
            }
        }
        if (has_probe_banner) {
            try l.banner(p, s.data.mcp_probe_status, if (s.data.mcp_probe_ok orelse true) .success else .danger);
        }
    }
    return mcps.len;
}

fn skillsSection(p: *Pane, data: *const pcol.ExtensionsState) !usize {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const bar = p.row(30);
    if (!bar.intersect(p.view).isEmpty()) {
        const lbl = s.local("Create skill", "新建技能");
        const bw = @min(bar.w, try l.buttonWidth(c, lbl, .plus));
        if (try l.accentButton(c, id("ext.skill.create.toggle"), rect(bar.x, bar.y + 1, bw, 28), lbl, .plus, true)) {
            s.ext_create_skill_open = !s.ext_create_skill_open;
            c.requestFrame();
        }
    }

    if (s.ext_create_skill_open) {
        const name_ed = try p.edit(id("ext.skill.name"), s.local("Skill name", "技能名称"), "", "code-review");
        const desc_ed = try p.edit(id("ext.skill.desc"), s.local("Description", "描述"), "", s.local("When and how to use this skill", "描述适用场景与用法"));
        const body_ed = try s.editor(id("ext.skill.body"), "", true);
        _ = try w.textArea(c, id("ext.skill.body"), p.row(84), body_ed, .{ .placeholder = "# Skill instructions (SKILL.md)…" });
        const sr = p.row(30);
        const trimmed = std.mem.trim(u8, name_ed.text(), " \t");
        if (!sr.intersect(p.view).isEmpty() and try rightAccentButton(c, id("ext.skill.create.save"), sr, s.local("Create skill", "创建技能"), .save, trimmed.len > 0)) {
            s.ext_create_skill_open = false;
            try f.emit(.{ .extension_create_skill = .{
                .name = trimmed,
                .description = std.mem.trim(u8, desc_ed.text(), " \t"),
                .content = body_ed.text(),
            } });
        }
    }

    const edit_lbl = s.local("Edit", "编辑");
    const edit_w = @max(62, try l.buttonWidth(c, edit_lbl, .pencil));
    var count: usize = 0;
    for (data.skills orelse &.{}) |item| {
        count += 1;
        const sk_id = m.keyed(id("skill.item"), item.key);
        const ctrl_w: f32 = 44 + 8 + edit_w + (if (!item.read_only) @as(f32, 6 + 28) else 0);
        const row = try p.flatRow(m.fallback(item.name, item.key), m.fallback(item.description, item.path), ctrl_w, 28, false);
        if (!row.intersect(p.view).isEmpty()) {
            if (try p.toggleAt(w.childId(sk_id, 0), rect(row.x, row.y, 44, 28), item.enabled)) |on| {
                var next_settings = data.settings;
                next_settings.shared_skill_overrides = try cloneOverridesWithToggle(c, data.settings.shared_skill_overrides, item.key, !on, null);
                try f.emit(.{ .extensions_save_settings = next_settings });
            }
            if (try l.glassButton(c, w.childId(sk_id, 1), rect(row.x + 52, row.y, edit_w, 28), edit_lbl, .pencil, true)) {
                s.ext_edit_skill_key = if (s.ext_edit_skill_key == sk_id) null else sk_id;
                try f.emit(.{ .extension_read_skill = item.key });
            }
            if (!item.read_only and (try w.iconButton(c, w.childId(sk_id, 2), rect(row.right() - 28, row.y, 28, 28), .trash, .{})).clicked) {
                try f.emit(.{ .extension_delete_skill = item.key });
            }
        }
        if (try runtimeScopeChips(p, sk_id, item.runtimes)) |next_rts| {
            var next_settings = data.settings;
            next_settings.shared_skill_overrides = try cloneOverridesWithToggle(c, data.settings.shared_skill_overrides, item.key, null, next_rts);
            try f.emit(.{ .extensions_save_settings = next_settings });
        }
        if (s.ext_edit_skill_key == sk_id) {
            const initial = if (m.equal(s.data.skill_editor_key, item.key)) s.data.skill_editor_content else "";
            const ed = try s.editor(w.childId(sk_id, 3), initial, true);
            _ = try w.textArea(c, w.childId(sk_id, 3), p.row(110), ed, .{ .placeholder = "SKILL.md content…" });
            const sr = p.row(30);
            if (!sr.intersect(p.view).isEmpty() and try rightAccentButton(c, w.childId(sk_id, 4), sr, s.local("Save skill", "保存技能"), .save, true)) {
                s.ext_edit_skill_key = null;
                try f.emit(.{ .extension_save_skill = .{ .key = item.key, .name = item.name, .description = item.description, .content = ed.text() } });
            }
        }
    }
    return count;
}

fn pluginsSection(p: *Pane, data: *const pcol.ExtensionsState) !usize {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const bar = p.row(30);
    if (!bar.intersect(p.view).isEmpty()) {
        const add_lbl = s.local("Create JS plugin", "新建 JS 脚本插件");
        const aw = @min(bar.w * 0.55, try l.buttonWidth(c, add_lbl, .plus));
        if (try l.accentButton(c, id("ext.plugin.create.toggle"), rect(bar.x, bar.y + 1, aw, 28), add_lbl, .plus, true)) {
            s.ext_create_plugin_open = !s.ext_create_plugin_open;
            c.requestFrame();
        }
        const imp_lbl = s.local("Import local plugin", "导入本地插件");
        const iw = @min(bar.w - aw - 8, try l.buttonWidth(c, imp_lbl, .folder_open));
        if (iw > 36 and try l.glassButton(c, id("ext.plugin.import"), rect(bar.x + aw + 8, bar.y + 1, iw, 28), imp_lbl, .folder_open, true)) {
            try f.emit(.extension_import_local_plugin);
        }
    }

    if (s.ext_create_plugin_open) {
        const pid_ed = try p.edit(id("ext.plugin.id"), s.local("Plugin ID", "插件 ID"), "", "my-plugin");
        const pname_ed = try p.edit(id("ext.plugin.name"), s.local("Name", "名称"), "", "My Script Plugin");
        const pdesc_ed = try p.edit(id("ext.plugin.desc"), s.local("Description", "描述"), "", "");
        const sr = p.row(30);
        const trimmed = std.mem.trim(u8, pid_ed.text(), " \t");
        if (!sr.intersect(p.view).isEmpty() and try rightAccentButton(c, id("ext.plugin.create.save"), sr, s.local("Create plugin", "创建插件"), .save, trimmed.len > 0)) {
            s.ext_create_plugin_open = false;
            try f.emit(.{ .extension_create_script_plugin = .{
                .id = trimmed,
                .name = m.fallback(std.mem.trim(u8, pname_ed.text(), " \t"), trimmed),
                .description = std.mem.trim(u8, pdesc_ed.text(), " \t"),
            } });
        }
    }

    const reload_lbl = s.local("Reload", "重载");
    const logs_lbl = s.local("Logs", "日志");
    const reload_w = try l.buttonWidth(c, reload_lbl, .refresh);
    const logs_w = try l.buttonWidth(c, logs_lbl, .scroll_text);
    var count: usize = 0;
    for (data.plugins orelse &.{}) |item| {
        count += 1;
        const pk = m.keyed(id("plugin.item"), m.fallback(item.id, item.key));
        const pid = m.fallback(item.id, item.key);
        const title = try f.fmt("{s}{s}", .{ m.fallback(item.name, pid), if (item.version.len > 0) try f.fmt(" v{s}", .{item.version}) else "" });
        const ctrl_w = 44 + 8 + reload_w + 6 + logs_w + 6 + 28;
        const row = try p.flatRow(title, m.fallback(item.description, item.source), ctrl_w, 28, false);
        if (!row.intersect(p.view).isEmpty()) {
            var x = row.x;
            if (try p.toggleAt(w.childId(pk, 0), rect(x, row.y, 44, 28), item.enabled)) |on| {
                var next_settings = data.settings;
                next_settings.shared_plugin_overrides = try cloneOverridesWithToggle(c, data.settings.shared_plugin_overrides, item.key, !on, null);
                try f.emit(.{ .extensions_save_settings = next_settings });
            }
            x += 52;
            if (try l.glassButton(c, w.childId(pk, 1), rect(x, row.y, reload_w, 28), reload_lbl, .refresh, true)) {
                try f.emit(.{ .extension_plugin_reload = pid });
            }
            x += reload_w + 6;
            if (try l.glassButton(c, w.childId(pk, 2), rect(x, row.y, logs_w, 28), logs_lbl, .scroll_text, true)) {
                s.ext_plugin_logs_open = if (s.ext_plugin_logs_open == pk) null else pk;
                try f.emit(.{ .extension_plugin_logs = pid });
            }
            if ((try w.iconButton(c, w.childId(pk, 3), rect(row.right() - 28, row.y, 28, 28), .trash, .{})).clicked) {
                try f.emit(.{ .extension_delete_plugin = pid });
            }
        }
        if (item.script_error.len > 0) try l.banner(p, item.script_error, .danger);
        if (item.pi_compat) |rep| try compatPanel(p, pid, rep);
        if (try runtimeScopeChips(p, pk, item.runtimes)) |next_rts| {
            var next_settings = data.settings;
            next_settings.shared_plugin_overrides = try cloneOverridesWithToggle(c, data.settings.shared_plugin_overrides, item.key, null, next_rts);
            try f.emit(.{ .extensions_save_settings = next_settings });
        }
        if (s.ext_plugin_logs_open == pk) {
            const box = p.row(96);
            if (!box.intersect(p.view).isEmpty()) {
                try c.border(box, 8, c.palette.code_bg, c.palette.border_subtle, 1 / c.scale);
                const inner = box.inset(.all(8));
                var lp = try l.Pane.begin(f, inner, inner.w, w.childId(pk, 4), &s.plugin_logs_scroll);
                defer lp.restore();
                const show_logs = m.equal(s.data.plugin_logs_id, pid) and s.data.plugin_logs.len > 0;
                if (!show_logs) {
                    try lp.note(s.local("No plugin logs yet.", "暂无插件日志。"));
                } else for (s.data.plugin_logs) |entry| {
                    const lr = lp.spacedRow(16, 2);
                    if (!lr.intersect(lp.view).isEmpty()) {
                        const txt = try f.fmt("[{s}] {s} {s}", .{ m.fallback(entry.level, "info"), entry.timestamp, entry.message });
                        try c.labelStyled(lr, txt, .{ .px = 11, .mono = true, .color = if (m.equal(entry.level, "error")) c.palette.danger else c.palette.text_muted });
                    }
                }
                try lp.finish();
            }
        }
    }
    return count;
}

fn hooksSection(p: *Pane, data: *const pcol.ExtensionsState) !usize {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const bar = p.row(30);
    if (!bar.intersect(p.view).isEmpty()) {
        const lbl = s.local("Add hook", "添加钩子");
        const bw = @min(bar.w, try l.buttonWidth(c, lbl, .plus));
        if (try l.accentButton(c, id("ext.hook.add"), rect(bar.x, bar.y + 1, bw, 28), lbl, .plus, true)) {
            s.ext_hook_form_open = !s.ext_hook_form_open;
            s.ext_hook_edit_key = null;
            c.requestFrame();
        }
    }

    if (s.ext_hook_form_open) {
        const events = [_]m.Str{ "PreToolUse", "PostToolUse", "Stop", "Notification", "SessionStart", "UserPromptSubmit" };
        if (try p.menu(id("ext.hook.event"), s.local("Event", "触发事件"), &events, @min(s.ext_hook_event, events.len - 1))) |ei| {
            s.ext_hook_event = ei;
            c.requestFrame();
        }
        const name_ed = try p.edit(id("ext.hook.name"), s.local("Hook name", "名称"), "", "lint-check");
        const match_ed = try p.edit(id("ext.hook.matcher"), s.local("Matcher", "匹配器"), "", "Bash|Write");
        const cmd_ed = try p.edit(id("ext.hook.cmd"), s.local("Command", "命令"), "", "npm run lint");
        const tout_ed = try p.edit(id("ext.hook.timeout"), s.local("Timeout (sec)", "超时（秒）"), "30", "30");
        const sr = p.row(30);
        const cmd_trim = std.mem.trim(u8, cmd_ed.text(), " \t");
        if (!sr.intersect(p.view).isEmpty() and try rightAccentButton(c, id("ext.hook.save"), sr, s.local("Save hook", "保存钩子"), .save, cmd_trim.len > 0)) {
            const nm = std.mem.trim(u8, name_ed.text(), " \t");
            const tout = std.fmt.parseInt(i64, std.mem.trim(u8, tout_ed.text(), " \t"), 10) catch 30;
            s.ext_hook_form_open = false;
            try f.emit(.{ .extension_save_hook = .{
                .id = m.fallback(nm, events[s.ext_hook_event]),
                .name = m.fallback(nm, events[s.ext_hook_event]),
                .event = events[s.ext_hook_event],
                .matcher = std.mem.trim(u8, match_ed.text(), " \t"),
                .command = cmd_trim,
                .timeout_sec = tout,
                .enabled = true,
            } });
        }
    }

    const hooks = data.hooks orelse &.{};
    const test_lbl = s.local("Test", "测试");
    const test_w = try l.buttonWidth(c, test_lbl, .play);
    for (hooks, 0..) |item, idx| {
        const hk = m.keyed(id("hook.item"), item.key);
        const desc = try f.fmt("{s}{s}", .{ m.fallback(item.config.event, "—"), if (item.config.matcher.len > 0) try f.fmt(" · {s}", .{item.config.matcher}) else "" });
        const has_banner = m.equal(s.data.hook_test_key, item.key) and s.data.hook_test_status.len > 0;
        const ctrl_w: f32 = 44 + 8 + test_w + (if (!item.read_only) @as(f32, 6 + 28 + 4 + 28) else 0);
        const row = try p.flatRow(m.fallback(item.config.name, item.key), desc, ctrl_w, 28, !has_banner and idx + 1 < hooks.len);
        if (!row.intersect(p.view).isEmpty()) {
            var x = row.x;
            if (try p.toggleAt(w.childId(hk, 0), rect(x, row.y, 44, 28), item.config.enabled)) |on| {
                var next_settings = data.settings;
                next_settings.shared_hook_overrides = try cloneOverridesWithToggle(c, data.settings.shared_hook_overrides, item.key, !on, null);
                try f.emit(.{ .extensions_save_settings = next_settings });
            }
            x += 52;
            if (try l.glassButton(c, m.keyed(id("hook.test"), item.key), rect(x, row.y, test_w, 28), test_lbl, .play, true)) {
                try f.emit(.{ .extension_test_hook = item.key });
            }
            x += test_w + 6;
            if (!item.read_only) {
                if ((try w.iconButton(c, w.childId(hk, 1), rect(x, row.y, 28, 28), .pencil, .{})).clicked) {
                    s.ext_hook_form_open = true;
                    s.ext_hook_edit_key = hk;
                    try (try s.editor(id("ext.hook.name"), "", false)).setText(item.config.name);
                    try (try s.editor(id("ext.hook.matcher"), "", false)).setText(item.config.matcher);
                    try (try s.editor(id("ext.hook.cmd"), "", false)).setText(item.config.command);
                    c.requestFrame();
                }
                if ((try w.iconButton(c, w.childId(hk, 2), rect(row.right() - 28, row.y, 28, 28), .trash, .{})).clicked) {
                    try f.emit(.{ .extension_delete_hook = m.fallback(item.config.id, item.key) });
                }
            }
        }
        if (has_banner) {
            try l.banner(p, s.data.hook_test_status, if (s.data.hook_test_ok orelse true) .success else .danger);
        }
    }
    return hooks.len;
}

fn marketSection(p: *Pane) !usize {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const query = try s.editor(id("market.query"), "", false);
    const entry = try w.textInput(c, id("market.query"), p.row(36), query, .{ .placeholder = s.local("Search Pi Market or enter npm package…", "搜索 Pi 市场或输入 npm 包名…") });
    if (entry.submitted) try f.emit(.{ .extension_search_market = query.text() });
    const bar = p.row(30);
    if (!bar.intersect(p.view).isEmpty()) {
        const q = std.mem.trim(u8, query.text(), " \t");
        const search_lbl = s.local("Search market", "搜索市场");
        const compat_lbl = s.local("Check compat", "检测兼容性");
        const install_lbl = s.local("Install package", "安装扩展包");
        const sw = @min(bar.w * 0.36, try l.buttonWidth(c, search_lbl, .search));
        const cw = @min(bar.w * 0.34, try l.buttonWidth(c, compat_lbl, .shield_check));
        const iw = @min(bar.w - sw - cw - 16, try l.buttonWidth(c, install_lbl, .download));
        if (try l.accentButton(c, id("market.search"), rect(bar.x, bar.y + 1, sw, 28), search_lbl, .search, true))
            try f.emit(.{ .extension_search_market = query.text() });
        if (cw > 36 and try l.glassButton(c, id("market.compat"), rect(bar.x + sw + 8, bar.y + 1, cw, 28), compat_lbl, .shield_check, q.len > 0))
            try f.emit(.{ .extension_pi_check_compat = q });
        if (iw > 36 and try l.accentButton(c, id("market.install"), rect(bar.x + sw + cw + 16, bar.y + 1, iw, 28), install_lbl, .download, q.len > 0))
            try f.emit(.{ .extension_pi_install = q });
    }
    if (s.data.pi_compat) |rep| try compatPanel(p, s.data.pi_compat_target, rep);

    const compat_short = s.local("Compat", "兼容性");
    const compat_sw = try l.buttonWidth(c, compat_short, .shield_check);
    var count: usize = 0;
    for (s.data.market, 0..) |item, i| {
        count += 1;
        const pkg = m.fallback(item.source, item.name);
        const mk = w.childId(id("market.item"), i);
        const title = try f.fmt("{s}{s}", .{ item.name, if (item.version.len > 0) try f.fmt(" v{s}", .{item.version}) else "" });
        const act_lbl = if (item.update_available) s.local("Update", "更新") else if (item.installed) s.local("Installed", "已安装") else s.local("Install", "安装");
        const act_icon: ?w.IconId = if (item.installed and !item.update_available) .check else .download;
        const act_w = try l.buttonWidth(c, act_lbl, act_icon);
        const row = try p.flatRow(title, item.description, compat_sw + 8 + act_w, 28, i + 1 < s.data.market.len);
        if (!row.intersect(p.view).isEmpty()) {
            if (try l.glassButton(c, w.childId(mk, 0), rect(row.x, row.y, compat_sw, 28), compat_short, .shield_check, true))
                try f.emit(.{ .extension_pi_check_compat = pkg });
            const act_r = rect(row.x + compat_sw + 8, row.y, act_w, 28);
            const actionable = !item.installed or item.update_available;
            const clicked = if (actionable)
                try l.accentButton(c, w.childId(mk, 1), act_r, act_lbl, act_icon, true)
            else
                try l.glassButton(c, w.childId(mk, 1), act_r, act_lbl, act_icon, false);
            if (clicked) {
                try f.emit(if (item.update_available) .{ .extension_pi_update = pkg } else .{ .extension_pi_install = pkg });
            }
        }
        if (item.compat) |rep| try compatPanel(p, item.name, rep);
    }
    return count;
}

fn hostImportSection(p: *Pane, data: *const pcol.ExtensionsState) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const h_skills = data.host_skills orelse &.{};
    const h_mcps = data.host_mcps orelse &.{};
    const h_plugins = data.host_plugins orelse &.{};
    const h_hooks = data.host_hooks orelse &.{};
    const total = h_skills.len + h_mcps.len + h_plugins.len + h_hooks.len;
    if (total == 0) return;

    try p.section(try f.fmt("{s} ({d})", .{ s.local("Host import candidates", "可从本机导入"), total }));
    for (h_skills, 0..) |cand, i| {
        const row = try p.flatRow(m.fallback(cand.name, cand.key), try f.fmt("Skill · {s}", .{m.fallback(cand.origin, cand.path)}), 112, 28, true);
        if (!row.intersect(p.view).isEmpty() and try l.settingsGlassButton(c, w.childId(id("host.skill"), i), row, if (cand.imported) s.local("Imported", "已导入") else s.local("Import", "导入"), .download, !cand.imported)) {
            try f.emit(.{ .extension_import_host = .{ .kind = .skill, .key = cand.key } });
        }
    }
    for (h_mcps, 0..) |cand, i| {
        const row = try p.flatRow(m.fallback(cand.config.name, cand.key), try f.fmt("MCP · {s}", .{m.fallback(cand.config.url, cand.config.command)}), 112, 28, true);
        if (!row.intersect(p.view).isEmpty() and try l.settingsGlassButton(c, w.childId(id("host.mcp"), i), row, if (cand.imported) s.local("Imported", "已导入") else s.local("Import", "导入"), .download, !cand.imported)) {
            try f.emit(.{ .extension_import_host = .{ .kind = .mcp, .key = cand.key } });
        }
    }
    for (h_plugins, 0..) |cand, i| {
        const row = try p.flatRow(m.fallback(cand.name, cand.key), try f.fmt("Plugin · {s}", .{m.fallback(cand.origin, cand.path)}), 112, 28, true);
        if (!row.intersect(p.view).isEmpty() and try l.settingsGlassButton(c, w.childId(id("host.plugin"), i), row, if (cand.imported) s.local("Imported", "已导入") else s.local("Import", "导入"), .download, !cand.imported)) {
            try f.emit(.{ .extension_import_host = .{ .kind = .plugin, .key = cand.key } });
        }
    }
    for (h_hooks, 0..) |cand, i| {
        const row = try p.flatRow(m.fallback(cand.config.name, cand.key), try f.fmt("Hook · {s}", .{cand.config.event}), 112, 28, i + 1 < h_hooks.len);
        if (!row.intersect(p.view).isEmpty() and try l.settingsGlassButton(c, w.childId(id("host.hook"), i), row, if (cand.imported) s.local("Imported", "已导入") else s.local("Import", "导入"), .download, !cand.imported)) {
            try f.emit(.{ .extension_import_host = .{ .kind = .hook, .key = cand.key } });
        }
    }
}

pub fn paint(p: *Pane) !void {
    const f = p.f;
    const s = f.s;
    const c = f.c;
    const data = &s.data.extensions;

    // Clean startup & Host live sync toggles
    try p.section(s.local("Extension runtime policy", "运行与同步策略"));
    const clean_val = data.settings.clean_startup orelse false;
    const live_val = data.settings.host_live orelse false;
    const clean_r = try p.flatRow(s.local("Clean startup isolation", "纯净启动隔离"), s.local("Isolate agent runs from unmanaged global CLI configs.", "隔离未托管的全局 CLI 配置，保持会话一致。"), 44, 24, true);
    if (try p.toggleAt(id("ext.clean_startup"), clean_r, clean_val)) |v| {
        var next = data.settings;
        next.clean_startup = v;
        s.data.extensions.settings = next;
        try f.emit(.{ .extensions_save_settings = next });
    }
    const live_r = try p.flatRow(s.local("Host live sync", "宿主机实时同步"), s.local("Automatically mirror enabled host CLI extensions.", "自动同步已启用的宿主机 CLI 扩展。"), 44, 24, false);
    if (try p.toggleAt(id("ext.host_live"), live_r, live_val)) |v| {
        var next = data.settings;
        next.host_live = v;
        s.data.extensions.settings = next;
        try f.emit(.{ .extensions_save_settings = next });
    }

    try p.section(s.local("Extension library", "已安装扩展"));
    const tabs = [_]m.Str{ s.local("MCP Servers", "MCP 服务器"), s.tr(.skills), s.tr(.plugins), s.tr(.hooks), s.local("Pi Market", "Pi 市场") };
    const reload_lbl = s.local("Reload", "重新加载");
    const reload_w = try l.buttonWidth(c, reload_lbl, .refresh);
    const r = p.row(32);
    if (r.w >= 620) {
        const seg_r = rect(r.x, r.y, r.w - reload_w - 8, 32);
        if (try p.segmentAt(id("ext.tabs"), seg_r, &tabs, s.extension_tab)) |i| {
            s.extension_tab = i;
            c.requestFrame();
        }
        if (!r.intersect(p.view).isEmpty() and try l.glassButton(c, id("ext.reload"), rect(r.right() - reload_w, r.y + 2, reload_w, 28), reload_lbl, .refresh, true)) {
            try f.emit(.extension_reload);
        }
    } else {
        if (r.w < 460) {
            if (try l.choice(f, id("ext.tabs"), r, &tabs, s.extension_tab)) |i| s.extension_tab = i;
        } else if (try p.segmentAt(id("ext.tabs"), r, &tabs, s.extension_tab)) |i| {
            s.extension_tab = i;
            c.requestFrame();
        }
        const rr = p.row(30);
        if (!rr.intersect(p.view).isEmpty() and try l.settingsGlassButton(c, id("ext.reload"), rr, s.local("Reload extensions", "重新加载扩展"), .refresh, true)) {
            try f.emit(.extension_reload);
        }
    }

    const count: usize = switch (s.extension_tab) {
        0 => try mcpSection(p, data),
        1 => try skillsSection(p, data),
        2 => try pluginsSection(p, data),
        3 => try hooksSection(p, data),
        else => try marketSection(p),
    };
    if (count == 0) try p.note(s.local("No entries", "暂无已配置条目"));

    try hostImportSection(p, data);
}
