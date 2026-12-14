const std = @import("std");
const ui = @import("ui");
const w = ui.widgets;
const m = @import("mod.zig");
const modal = @import("settings_modal.zig");
const studio = @import("tabs_advanced.zig");
const t = std.testing;
const Tester = ui.tester.Tester;
const rect = w.rect;
const projects = [_]m.protocol.Project{
    .{ .ID = "docs", .Name = "Design notes", .Path = "D:/notes" },
    .{ .ID = "renderer", .Name = "Renderer", .Path = "D:/graphics/renderer", .Pinned = true },
    .{ .ID = "old", .Name = "Obsolete", .Path = "D:/old", .Archived = true },
};
const data = m.SettingsData{
    .projects = &projects,
    .threads = &.{ .{ .ID = "scene", .Title = "Review scene compiler" }, .{ .ID = "arch", .Title = "Bootstrap", .Archived = true } },
    .settings = .{ .model_providers = &.{.{ .id = "gemini", .name = "Gemini", .api = "google", .base_url = "https://example.test", .api_key = "private-fixture", .models = &.{.{ .id = "flash", .name = "Flash", .efforts = &.{ "low", "high" } }} }} },
    .runtimes = &.{
        .{ .ID = "CoDeX", .Name = "AGY", .Available = true, .Models = &.{.{ .id = "gpt", .name = "GPT" }} },
        .{ .ID = "agy", .Name = "Google Antigravity", .Available = true, .Models = &.{.{ .id = "neon", .name = "Gemini 4 Neon", .efforts = &.{ "low", "medium", "high", "xhigh", "max", "ultra" }, .default_effort = "xhigh", .context_window = .{ .max = 1_000_000 } }} },
        .{ .ID = "claude", .Name = "Claude Code", .Available = true, .Models = &.{.{ .id = "opus", .name = "Opus" }} },
        .{ .ID = "dim", .Name = "DimAgent", .Models = &.{.{ .id = "local", .name = "Local" }} },
        .{ .ID = "pi", .Name = "Pi Coding Agent", .Available = true, .Models = &.{ .{ .id = "pi-local" }, .{ .id = "gemini/flash", .name = "Flash", .custom_provider_id = "gemini", .resolved_id = "flash" } } },
    },
    .daemon = .{ .Version = "1.2", .BuildID = "test-build" },
    .daemon_pid = 734,
    .storage = .{ .store = .{ .db_bytes = 80123 } },
    .usage = .{ .{ .tokens = 900, .cost_usd = 0.07 }, .{ .tokens = 6000, .cost_usd = 0.40 }, null },
    .quotas = &.{.{ .provider_name = "Gemini", .quota = .{ .buckets = &.{.{ .label = "Requests", .used_percent = 32 }} } }},
    .rules = &.{.{ .id = "weekly", .name = "Weekly review", .schedule = "Mondays, 09:00", .enabled = true }},
    .extensions = .{ .mcps = &.{.{ .key = "docs", .config = .{ .name = "Documentation" } }} },
    .relay = .{ .status = "Connected", .peers = &.{.{ .label = "Laptop", .peer_id = "peer-1" }} },
    .sandbox_backends = &.{ .{ .id = "none", .name = "Host" }, .{ .id = "wsl", .name = "WSL", .implemented = true, .available = true } },
};
const opener = 0x98765;
const Harness = struct {
    s: m.SettingsState,
    active: bool = false,
    steps: usize = 0,
    last: ?m.SettingsAction = null,
    count: usize = 0,
    fn init() Harness {
        var s = m.SettingsState.init(t.allocator);
        s.prefs.Language = "en";
        s.data = data;
        return .{ .s = s };
    }
    fn workbench(h: *Harness, c: *w.UiContext, r: w.Rect) !void {
        try c.scheduler.register(0x775, .workbench, h.active);
        if (h.active and !c.paused() and c.dt > 0) h.steps += 1;
        try c.box(rect(0, 0, 258, r.h), 0, c.palette.sidebar);
        try c.label(rect(18, 18, 220, 32), "Projects", 21, c.palette.text, false);
        for (0..15) |i| {
            const y = 70 + ui.scene.number(i) * 43;
            try c.icon(if (i < 2) .folder else .message_square, rect(20, y + 5, 18, 18), c.palette.icon_muted);
            try c.label(rect(48, y, 200, 28), ([_]m.Str{ "Renderer", "Design notes", "Review scene compiler", "Investigate timing", "Update tests" })[i % 5], 14, c.palette.text, false);
        }
        try c.box(rect(r.w - 300, 0, 300, r.h), 0, c.palette.bg2);
        try c.label(rect(r.w - 280, 15, 240, 38), "Workspace", 18, c.palette.text, false);
        for ([_]m.Str{ "src", "renderer.zig", "scene.zig", "README.md" }, 0..) |name, i| try c.label(rect(r.w - 260, 72 + 32 * ui.scene.number(i), 210, 28), name, 13, c.palette.text_muted, false);
        const editor = rect(286, 85, @max(80, r.w - 618), r.h - 188);
        try c.border(editor, 12, c.palette.message_surface, c.palette.border, 1);
        try c.label(rect(editor.x + 18, editor.y + 16, editor.w - 36, 32), "Review the latest changes", 20, c.palette.text, false);
        for (0..10) |i| {
            const y = editor.y + 68 + 48 * ui.scene.number(i);
            try c.box(rect(editor.x + 16, y, editor.w - 32, 38), 6, if (i % 3 == 0) c.palette.success_surface else c.palette.code_bg);
            try c.label(rect(editor.x + 28, y, editor.w - 60, 38), if (i % 3 == 0) "+  try scene.render();" else "   const scene = renderer.scene;", 13, c.palette.text_muted, false);
        }
        try c.box(rect(276 + ui.scene.number(h.steps % 50), 36, 8, 8), 4, c.palette.run_accent);
        _ = try w.button(c, opener, rect(18, r.h - 48, 150, 34), .{ .label = "Workbench", .leading = .settings });
    }
    fn collect(h: *Harness, actions: []const m.SettingsAction) void {
        for (actions) |action| {
            h.count += 1;
            h.last = action;
            switch (action) {
                .select_model_default => |v| h.s.data.selected_model = v,
                else => {},
            }
        }
    }
    fn paint(c: *w.UiContext, r: w.Rect) !void {
        const h: *Harness = @ptrCast(@alignCast(c.user_data.?));
        h.last = null;
        try h.workbench(c, r);
        h.collect(try m.paintSettingsModal(c, r, &h.s));
        h.collect(try m.paintCommandPalette(c, r, &h.s));
        h.collect(try m.paintProjectPicker(c, r, &h.s));
    }
};
fn bounds(a: *Tester, key: u64) !w.Rect {
    for (a.ctx.layout.regions.items) |region| if (region.id == key) {
        const r = region.rect.intersect(region.clip);
        if (!r.isEmpty()) return r;
    };
    return error.ControlNotVisible;
}
fn click(a: *Tester, key: u64) !void {
    const r = try bounds(a, key);
    const x = r.x + r.w / 2;
    const y = r.y + r.h / 2;
    try t.expectEqual(@as(?u64, key), a.hitIdAt(x, y));
    try a.click(x, y);
    try a.advance(16);
}
test "store projections carry daily, seven-day and thirty-day usage and daemon state" {
    const app = @import("app");
    var store = try app.AppStore.init(t.allocator, "test");
    defer store.deinit();
    store.daemon = try m.protocol.parse(m.protocol.ConnectInfo, t.allocator, "{\"Version\":\"1.2\",\"ActiveRuns\":2}");
    store.usage = try m.protocol.parse(m.protocol.UsageStats, t.allocator, "{}");
    const days = try store.usage.?.arena.allocator().alloc(m.protocol.UsageDayBucket, 30);
    for (days, 1..) |*day, i| day.* = .{ .total_tokens = @intCast(i) };
    store.usage.?.value.daily = days;
    store.cli_capabilities = try m.protocol.parse(m.protocol.CliTerminalCapabilities, t.allocator,
        \\{"config":{"host":"tern","shell":"nushell","program_resume":false},"hosts":[{"id":"tern","available":true}],"shells":[{"id":"nushell","path":"nu.exe"}],"launch_preview":"tern preview"}
    );
    const view = m.SettingsData.fromStore(&store);
    try t.expectEqualStrings("tern", view.cli_capabilities.config.host);
    try t.expectEqual(false, view.cli_capabilities.config.program_resume);
    try t.expect(view.cli_capabilities.hosts.?[0].available);
    try t.expectEqualStrings("nu.exe", view.cli_capabilities.shells.?[0].path);
    try t.expectEqualStrings("tern preview", view.cli_capabilities.launch_preview);
    try t.expectEqualStrings("1.2", view.daemon.?.Version);
    try t.expectEqual(@as(usize, 30), view.usage_stats.?.daily.?.len);
    for ([_]u64{ 30, 189, 465 }, view.usage) |tokens, summary| {
        try t.expectEqual(tokens, summary.?.tokens);
        try t.expect(summary.?.cost_usd == null);
    }
}

test "preference controls update the resolved material and localized rail filter" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.appearance);
    a.setView(Harness.paint, &h);
    try a.frame();
    try expectLabel(a, "Appearance", .{ .px = 12, .weight = .medium });
    try click(a, w.childId(m.id("theme"), 1));
    try t.expectEqual(m.Theme.nebula, h.last.?.set_theme_preset);
    for ([_]@import("app").prefs.AppearanceMode{ .system, .light, .dark }, 0..) |mode, i| {
        try click(a, w.childId(m.id("appearance.mode"), i));
        try t.expectEqual(mode, h.last.?.set_appearance);
    }
    try click(a, m.id("glass"));
    try a.keyDown(.end, .{});
    try a.frame();
    try t.expectEqual(@as(u8, 100), h.last.?.set_glass_transparency);
    const colors = h.s.appearancePalette(false);
    try t.expect(colors.dark);
    try t.expectEqual(m.Theme.nebula, colors.preset);
    try t.expectEqual(@as(f32, 1), colors.glass_level);
    try click(a, w.childId(m.id("language"), 0));
    try t.expectEqual(m.Language.zh_CN, h.last.?.set_language);
    try t.expectError(error.ControlNotVisible, bounds(a, m.id("settings.search")));
    try t.expectError(error.ControlNotVisible, bounds(a, m.id("settings.search.toggle")));
    try click(a, modal.tabId(.sandbox));
    try t.expectEqual(m.SettingsTab.sandbox, h.last.?.select_tab);
}

test "localized shell keeps the two rail groups and breadcrumb around a centered scrolling page" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.appearance);
    a.setView(Harness.paint, &h);
    for ([_]m.Str{ "en", "zh" }) |language| {
        h.s.prefs.Language = language;
        try a.frame();
        const group_names = if (h.s.language() == .en)
            [2]m.Str{ "App", "Agents" }
        else
            [2]m.Str{ "应用", "Agent" };
        for (group_names) |label| try expectLabel(a, label, .{ .px = 11, .weight = .medium });
        try expectLabel(a, h.s.tr(.settings), .{ .px = 14.5, .weight = w.numericWeight(650) });
        try expectLabel(a, h.s.tr(.settings), .{ .px = 12, .weight = .medium });
        try expectLabel(a, h.s.tr(.general_appearance), .{ .px = 12, .weight = w.numericWeight(580) });
        try expectLabel(a, h.s.tr(.general_appearance), .{ .px = 20, .weight = .bold });
        try expectLabel(a, if (@import("builtin").os.tag == .macos) "⎋" else "Esc", .{ .px = 11 });
        var previous_y: f32 = 0;
        for ([_]m.SettingsTab{ .appearance, .projects, .archived, .shortcuts, .agents, .model_providers, .cli_terminal, .sandbox, .extensions, .automation, .relay, .usage, .data_storage, .about }) |tab| {
            const row = try bounds(a, modal.tabId(tab));
            try t.expectEqual(@as(f32, 34), row.h);
            try t.expect(row.y >= previous_y);
            previous_y = row.bottom();
            try expectLabel(a, tab.label(h.s.language()), .{ .px = 13, .weight = .medium });
        }
    }
    const sheet = try bounds(a, m.id("settings.modal"));
    const rail = try bounds(a, m.id("settings.rail"));
    const page = try bounds(a, w.childId(m.id("settings.page"), 0));
    const close = try bounds(a, m.id("settings.close"));
    try t.expectEqual(sheet.y + 50, rail.y);
    try t.expectEqual(sheet.y + 40, page.y);
    try t.expectEqual(sheet.right() - 12, close.right());
    try t.expectEqual(sheet.y + 20, close.y + close.h / 2);
    const first = try bounds(a, w.childId(m.id("theme"), 0));
    const last = try bounds(a, m.id("reduce.motion"));
    try t.expectEqual(@as(f32, 980), last.right() + 16 - first.x);
    try t.expectEqual(page.x + page.w / 2, (last.right() + 16 + first.x) / 2);
    for (std.enums.values(m.SettingsTab)) |tab| {
        const width: f32 = switch (tab) {
            .usage => 1280,
            .agents, .extensions => 1080,
            else => 980,
        };
        try t.expectEqual(width, modal.columnWidth(tab, 1600));
        try t.expectEqual(@as(f32, 452), modal.columnWidth(tab, 500));
    }
    a.height = 500;
    try a.frame();
    const fixed_close = try bounds(a, m.id("settings.close"));
    const short_rail = try bounds(a, m.id("settings.rail"));
    try t.expectError(error.ControlNotVisible, bounds(a, modal.tabId(.data_storage)));
    try a.wheel(short_rail.x + 30, short_rail.y + 80, 500);
    try a.frame();
    _ = try bounds(a, modal.tabId(.data_storage));
    try t.expectEqual(@as(f32, 0), h.s.pages[0].offset);
    const rail_offset = h.s.rail_scroll.offset;
    const short_page = try bounds(a, w.childId(m.id("settings.page"), 0));
    try a.wheel(short_page.x + 30, short_page.y + 80, 360);
    try a.frame();
    try t.expect(h.s.pages[0].offset > 0);
    try t.expectError(error.ControlNotVisible, bounds(a, w.childId(m.id("theme"), 0)));
    try t.expectEqual(rail_offset, h.s.rail_scroll.offset);
    try t.expectEqual(fixed_close, try bounds(a, m.id("settings.close")));
    try click(a, m.id("settings.close"));
    try t.expect(!h.s.open and h.last.? == .close_settings);
    a.width = 380;
    a.height = 760;
    h.s.pages[0].offset = 0;
    h.s.show(.appearance);
    try a.frame();
    const system = try bounds(a, w.childId(m.id("appearance.mode"), 0));
    const dark = try bounds(a, w.childId(m.id("appearance.mode"), 2));
    try t.expect(system.w >= 100 and dark.y >= system.bottom());
    try click(a, w.childId(m.id("appearance.mode"), 2));
    try t.expectEqual(@import("app").prefs.AppearanceMode.dark, h.last.?.set_appearance);
}

fn railPill(a: *Tester, row: w.Rect) !w.Rect {
    for (a.ctx.scene.items.items) |item| {
        const q = item.i.rect;
        if (item.i.params[2] == 4 and item.stops_len == 3 and q[2] > row.w / 2 and
            @abs(q[0] + q[2] / 2 - (row.x + row.w / 2)) < 0.01) return rect(q[0], q[1], q[2], q[3]);
    }
    return error.MissingRailPill;
}

test "rail pill stays within 1.6 row heights when jumping from tab 12 to tab 0" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.data_storage);
    a.setView(Harness.paint, &h);
    try a.frame();
    try a.advance(350);
    const start = try bounds(a, modal.tabId(.data_storage));
    const end = try bounds(a, modal.tabId(.appearance));
    try t.expectEqual(start, try railPill(a, start));
    try click(a, modal.tabId(.appearance));
    var stretched = false;
    for (0..40) |_| {
        try a.advance(8);
        const pill = try railPill(a, end);
        try t.expect(pill.h <= end.h * 1.6);
        if (pill.h > end.h and pill.y < start.y and pill.y > end.y) stretched = true;
    }
    try t.expect(stretched);
    try t.expectEqual(end, try railPill(a, end));
}

test "compact Settings uses scrolling text tabs at window widths below 840" {
    const a = try Tester.init(t.allocator, 839, 760, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.appearance);
    a.setView(Harness.paint, &h);
    try a.frame();
    const sheet = try bounds(a, m.id("settings.modal"));
    const strip = try bounds(a, m.id("settings.compact.tabs"));
    try t.expectEqual(sheet.y + 44, strip.y);
    try t.expectEqual(@as(f32, 34), strip.h);
    try a.wheel(strip.x + 20, strip.y + 12, 2000);
    try a.frame();
    try click(a, modal.tabId(.about));
    try t.expectEqual(m.SettingsTab.about, h.s.tab);
    a.width = 840;
    try a.frame();
    _ = try bounds(a, m.id("settings.rail"));
    try t.expectError(error.ControlNotVisible, bounds(a, m.id("settings.compact.tabs")));
}

test "provider and sandbox edits survive independent snapshot refreshes" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.model_providers);
    a.setView(Harness.paint, &h);
    try a.frame();
    const provider = studio.providerId("gemini", false);
    try click(a, provider);
    try click(a, w.childId(provider, 2));
    try a.keyDown(.a, .{ .ctrl = true });
    try a.textInput("new-fixture-key");
    try a.frame();
    var cfg = data.settings.model_providers.?[0];
    cfg.base_url = "https://updated.test";
    h.s.data.settings.model_providers = (&cfg)[0..1];
    try a.frame();
    try click(a, w.childId(provider, 3));
    try t.expectEqualStrings("new-fixture-key", h.last.?.provider_test_connection.api_key);
    try t.expectEqualStrings(cfg.base_url, h.last.?.provider_test_connection.base_url);
    try click(a, w.childId(provider, 4));
    try t.expect(h.last.? == .provider_fetch_models);
    try click(a, w.childId(provider, 5));
    try t.expectEqualStrings("gemini", h.last.?.provider_save.id);
    try click(a, modal.tabId(.sandbox));
    h.s.data.settings.sandbox.extra_binds = &.{ .{ .path = "/docs", .access = "ro" }, .{ .path = "/work", .access = "rw" } };
    h.s.data.sandbox_backends = &.{ data.sandbox_backends[0], data.sandbox_backends[1], .{ .id = "docker", .name = "Docker" } };
    try a.frame();
    const host = try bounds(a, m.keyed(m.id("sandbox.mode"), "none"));
    const wsl_id = m.keyed(m.id("sandbox.mode"), "wsl");
    const wsl = try bounds(a, wsl_id);
    const docker = try bounds(a, m.keyed(m.id("sandbox.mode"), "docker"));
    try t.expectEqual(host.y, wsl.y);
    try t.expectEqual(host.w, wsl.w);
    try t.expect(wsl.x > host.right() and docker.y > host.bottom());
    try t.expectEqual(host.x, docker.x);
    try click(a, wsl_id);
    try click(a, m.id("sandbox.network"));
    h.s.pages[@backingInt(m.SettingsTab.sandbox)].offset = 320;
    try a.frame();
    try click(a, m.id("sandbox.roots"));
    try a.textInput("/build");
    try a.keyDown(.enter, .{});
    try a.frame();
    h.s.pages[@backingInt(m.SettingsTab.sandbox)].offset = 700;
    try a.frame();
    try click(a, w.childId(m.id("sandbox.actions"), 0));
    const config = h.last.?.sandbox_test;
    try t.expectEqualStrings("wsl", config.backend);
    try t.expectEqual(false, config.network.?);
    try t.expectEqual(@as(usize, 3), config.extra_binds.?.len);
    try t.expectEqualStrings("ro", config.extra_binds.?[0].access);
    try t.expectEqualStrings("/work", config.extra_binds.?[1].path);
    try t.expectEqualStrings("/build", config.extra_binds.?[2].path);
    try click(a, w.childId(m.id("sandbox.actions"), 1));
    try t.expect(h.last.? == .sandbox_save);
    try t.expectEqualStrings("none", h.last.?.sandbox_save.backend);
}

test "archived sessions expand and collapse independently by project" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.data.threads = &.{
        .{ .ID = "notes", .ProjectID = "docs", .Archived = true },
        .{ .ID = "scene", .ProjectID = "renderer", .Archived = true },
        .{ .ID = "live", .ProjectID = "docs" },
    };
    h.s.show(.archived);
    a.setView(Harness.paint, &h);
    try a.frame();
    const docs = m.keyed(m.id("archived.project"), "docs");
    const renderer = m.keyed(m.id("archived.project"), "renderer");
    const notes = w.childId(m.keyed(m.id("archived"), "notes"), 0);
    const scene = w.childId(m.keyed(m.id("archived"), "scene"), 0);
    try t.expectError(error.ControlNotVisible, bounds(a, notes));
    try click(a, docs);
    _ = try bounds(a, notes);
    try t.expectError(error.ControlNotVisible, bounds(a, scene));
    try t.expectError(error.ControlNotVisible, bounds(a, w.childId(m.keyed(m.id("archived"), "live"), 0)));
    try click(a, renderer);
    try click(a, docs);
    try t.expectError(error.ControlNotVisible, bounds(a, notes));
    try click(a, scene);
    try t.expectEqualStrings("scene", h.last.?.thread_unarchive);
}

test "all 14 Settings tabs settle to strict 0 FPS under both idle and active workbench" {
    const a = try Tester.init(t.allocator, 1600, 1000, true);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    a.setView(Harness.paint, &h);
    for ([_]bool{ false, true }) |active| {
        h.active = active;
        try a.advance(16);
        try t.expectEqual(active, a.frameRequested());
        h.s.show(.appearance);
        try a.advance(16);
        const frozen = h.steps;
        for (0..14) |i| {
            const tab: m.SettingsTab = @fromBackingInt(@intCast(i));
            try click(a, modal.tabId(tab));
            try t.expectEqual(tab, h.s.tab);
            for (0..5) |_| try a.advance(250);
            try t.expect(!a.frameRequested() and a.ctx.next_wake_at == 0);
            try t.expectEqual(frozen, h.steps);
            try t.expectEqual(ui.scene.Mode.unchanged, a.mode);
            try t.expectEqual(@as(u32, 0), a.lastStats().draw_calls);
        }
        try a.keyDown(.escape, .{});
        try a.advance(16);
        try t.expect(!h.s.open);
        try t.expect(a.frameRequested());
        try t.expect(h.last.? == .close_settings);
        // Settle the 130ms sheet exit transition before checking steady workbench animation resume.
        try a.advance(160);
        try a.advance(16);
        try t.expectEqual(active, a.frameRequested());
        try t.expectEqual(active, h.steps > frozen);
        std.debug.print("14/14 tabs idle, workbench active={} | immediate close redraw, animation resumes={}\n", .{ active, active });
    }
}
fn hit(a: *Tester, label: m.Str) !void {
    const stats = a.lastStats();
    try t.expectEqual(ui.scene.Mode.hit, a.mode);
    try t.expectEqual(@as(u32, @backingInt(ui.scene.Mode.hit)), stats.mode);
    try t.expectEqual(@as(u32, 0), stats.blur_passes);
    try t.expect(a.frame_ns > 0);
    std.debug.print("{s} | 1600x1000 {s} | KEPHAL_VK_BACKDROP_HIT | blur_passes=0 | {s} {d}.{d:0>3} us\n", .{ std.mem.sliceTo(&stats.adapter_name, 0), label, ui.vk_renderer.FrameTimer.source, @divTrunc(a.frame_ns, 1000), @rem(a.frame_ns, 1000) });
}
test "RTX 5070 live Vulkan backdrop hit during Settings hover and tab switching" {
    const a = try Tester.init(t.allocator, 1600, 1000, true);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.active = true;
    a.setView(Harness.paint, &h);
    try a.advance(16);
    h.s.show(.appearance);
    try a.advance(16);
    try t.expectEqual(ui.scene.Mode.miss, a.mode);
    try t.expect(a.lastStats().blur_passes > 0);
    const gpu = a.lastStats().adapter_name;
    try t.expect(std.mem.sliceTo(&gpu, 0).len > 0);
    // Let the 180ms sheet entrance animation settle so subsequent rail hovers hit cached backdrop.
    try a.advance(220);
    try a.advance(16);
    const nav = try bounds(a, modal.tabId(.agents));
    try a.moveMouse(nav.x + 10, nav.y + 10);
    try a.advance(16);
    try hit(a, "rail hover");
    try click(a, modal.tabId(.agents));
    try hit(a, "Agents tab");
    try click(a, modal.tabId(.model_providers));
    try hit(a, "Model Studio tab");
    try click(a, modal.tabId(.appearance));
    try hit(a, "Appearance tab");
    for ([_]m.SettingsTab{ .shortcuts, .data_storage, .usage, .projects, .extensions, .relay, .cli_terminal, .archived, .sandbox, .about }) |tab| {
        try click(a, modal.tabId(tab));
        try hit(a, tab.label(.en));
    }
    try click(a, modal.tabId(.automation));
    try hit(a, "Automation tab");
    try click(a, modal.tabId(.appearance));
    const pane = try bounds(a, w.childId(m.id("settings.page"), 0));
    try a.wheel(pane.x + 30, pane.y + 88, 220);
    try a.advance(16);
    try t.expect(h.s.pages[0].offset > 0);
    try hit(a, "detail scroll");
}
test "Model Studio unified selection and Tab 3 Backend Restart" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.model_providers);
    a.setView(Harness.paint, &h);
    try a.frame();
    for ([_]m.Str{ "gemini", "codex", "agy", "claude", "dim", "pi" }, [_]m.Str{ "flash", "gpt", "neon", "opus", "local", "pi-local" }, 0..) |provider, model, i| {
        const pid = studio.providerId(provider, i != 0);
        try click(a, pid);
        try click(a, studio.modelId(pid, model));
        try t.expect(h.last.? == .select_model_default);
        try t.expectEqualStrings(if (i == 0) "pi" else provider, h.last.?.select_model_default.provider);
        try t.expectEqualStrings(if (i == 0) "gemini/flash" else model, h.last.?.select_model_default.model);
        try click(a, w.childId(studio.modelId(pid, model), 0));
        try t.expect(h.last.? == .toggle_favorite_model);
    }
    try click(a, modal.tabId(.data_storage));
    try click(a, m.id("daemon.restart"));
    try t.expect(h.last.? == .restart_backend_daemon);
    h.s.data.daemon.?.ActiveDAGRuns = 2;
    try click(a, m.id("daemon.restart"));
    try t.expect(h.last == null);
    try click(a, m.id("restart.confirm"));
    try t.expect(h.last.? == .restart_backend_daemon);
}
test "Command Palette and Project Picker fuzzy navigation, activation, dismissal and focus restoration" {
    const a = try Tester.init(t.allocator, 1024, 768, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    a.setView(Harness.paint, &h);
    try a.frame();
    try click(a, opener);
    try a.keyDown(@fromBackingInt('K'), .{ .ctrl = true });
    try a.frame();
    try t.expectEqual(@as(?u64, m.id("palette.search")), a.ctx.layout.focused);
    try a.textInput("rvsc");
    try a.frame();
    try a.keyDown(.enter, .{});
    try a.frame();
    try t.expect(!h.s.palette.open);
    try t.expectEqualStrings("scene", h.last.?.palette_execute.thread);
    try t.expectEqual(@as(?u64, opener), a.ctx.layout.focused);
    for ([_]m.Str{ "prvdrs", "nblgls", "nwssn" }, 0..) |q, i| {
        try h.s.showPalette();
        try a.frame();
        try a.textInput(q);
        try a.frame();
        try a.keyDown(.down, .{});
        try a.keyDown(.up, .{});
        try a.keyDown(.enter, .{});
        try a.frame();
        switch (i) {
            0 => try t.expect(h.last.?.palette_execute == .tab),
            1 => try t.expectEqual(m.Theme.nebula, h.last.?.palette_execute.theme),
            else => try t.expectEqualStrings("new_session", h.last.?.palette_execute.command),
        }
    }
    try h.s.showProjectPicker();
    try a.frame();
    const picker = try bounds(a, m.id("picker.modal"));
    try t.expectEqual(@as(f32, 560), picker.w);
    try t.expectEqual(@as(f32, 84), picker.y);
    for (1..5) |page| try t.expectEqual(@as(f32, 52), (try bounds(a, w.childId(m.id("picker.tabs"), page))).h);
    // Hovering a different source row must NOT hijack keyboard Up/Down selection.
    const row_clone = try bounds(a, w.childId(m.id("picker.tabs"), 3));
    try a.moveMouse(row_clone.x + row_clone.w / 2, row_clone.y + row_clone.h / 2);
    try a.frame();
    try a.keyDown(.down, .{});
    try a.frame();
    try t.expectEqual(@as(usize, 1), h.s.picker.selected);
    try a.keyDown(.enter, .{});
    try a.frame();
    try t.expectEqual(@as(u8, 1), h.s.picker_tab);
    try a.frame();
    try click(a, m.id("picker.back"));
    try a.frame();
    try click(a, m.id("picker.search"));
    try a.textInput("GitHub");
    try a.frame();
    try a.keyDown(.enter, .{});
    try a.frame();
    try t.expectEqual(@as(u8, 4), h.s.picker_tab);
    try a.keyDown(.escape, .{});
    try a.frame();
    try t.expect(h.last.? == .close_project_picker);
    try t.expectEqual(@as(?u64, opener), a.ctx.layout.focused);

    // Local folder fast directory browser: typing directory path, Up/Down selection, Tab/Enter browse & submit.
    var tmp_dir = t.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.createDirPath(t.io, "alpha-app");
    try tmp_dir.dir.createDirPath(t.io, "beta-lib");
    const tmp_abs = try tmp_dir.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(tmp_abs);
    const tmp_slash = try t.allocator.dupe(u8, tmp_abs);
    defer t.allocator.free(tmp_slash);
    for (tmp_slash) |*ch| if (ch.* == '\\') {
        ch.* = '/';
    };

    try h.s.showProjectPicker();
    try a.frame();
    // Typing a filesystem path directly on Sources jumps straight into Local folder with that path.
    const partial_query = try std.fmt.allocPrint(t.allocator, "{s}/alp", .{tmp_slash});
    defer t.allocator.free(partial_query);
    try a.textInput(partial_query);
    try a.frame();
    try a.keyDown(.enter, .{});
    try a.frame();
    try t.expectEqual(@as(u8, 1), h.s.picker_tab);
    // Down selects the matching directory row ("alpha-app"), Tab enters it.
    try a.keyDown(.down, .{});
    try a.frame();
    try t.expectEqual(@as(isize, 0), h.s.picker_dir_index);
    try a.keyDown(.tab, .{});
    try a.frame();
    try t.expectEqual(@as(isize, -1), h.s.picker_dir_index);
    const path_ed = try h.s.editor(m.id("picker.import.path"), "", false);
    try t.expect(std.mem.endsWith(u8, path_ed.text(), "alpha-app/"));
    // Enter on exact valid folder submits project_import_path.
    try a.keyDown(.enter, .{});
    try a.frame();
    try t.expect(!h.s.picker.open);
    try t.expect(h.last.? == .project_import_path);
    try t.expect(std.mem.endsWith(u8, h.last.?.project_import_path.path, "alpha-app"));
    try h.s.showPalette();
    try a.frame();
    try a.keyDown(.escape, .{});
    try a.frame();
    try t.expect(h.last.? == .close_palette);
    try t.expectEqual(@as(?u64, opener), a.ctx.layout.focused);

    h.s.show(.projects);
    try a.frame();
    try click(a, modal.tabId(.shortcuts));
    try a.keyDown(@fromBackingInt('K'), .{ .ctrl = true });
    try a.frame();
    try t.expectEqual(@as(?u64, m.id("palette.search")), a.ctx.layout.focused);
    try a.keyDown(.escape, .{});
    try a.frame();
    try t.expect(h.s.open);
    try t.expectEqual(@as(?u64, modal.tabId(.shortcuts)), a.ctx.layout.focused);
}

// Match a shaped run in the painted scene, including its font, weight and glyph order.
fn expectLabel(a: *Tester, text: m.Str, opts: w.LabelOptions) !void {
    _ = try labelBounds(a, text, opts, null);
}

fn labelBounds(a: *Tester, text: m.Str, opts: w.LabelOptions, area: ?w.Rect) !w.Rect {
    const c = a.ctx;
    const page = c.scene;
    var reference = ui.scene.Scene.init(t.allocator, a.width, a.height, c.palette.canvas);
    defer reference.deinit();
    c.scene = &reference;
    defer c.scene = page;
    try c.labelStyled(rect(0, 0, 2000, 42), text, opts);
    return glyphRunBounds(page, &reference, text, area, false);
}

fn expectNumber(a: *Tester, text: m.Str, size: f32, weight: w.FontWeight, area: w.Rect) !void {
    const c = a.ctx;
    var reference = ui.scene.Scene.init(t.allocator, a.width, a.height, c.palette.canvas);
    defer reference.deinit();
    var line = try c.text.layoutLines(c.temp(), text, .{ .px = size * c.scale, .tnum = true, .weight = weight }, 0, .none, false);
    defer line.deinit();
    try line.emitGlyphs(&reference, 0, 0, c.palette.text);
    _ = try glyphRunBounds(c.scene, &reference, text, area, false);
}

// Shape the whole line so glyphs have the same subpixel positions as the preview.
fn expectZigLine(a: *Tester, text: m.Str, size: f32, tokens: []const struct { m.Str, w.Color }) !void {
    const c = a.ctx;
    var reference = ui.scene.Scene.init(t.allocator, a.width, a.height, c.palette.canvas);
    defer reference.deinit();
    var line = try c.text.layoutLines(c.temp(), text, .{ .px = size * c.scale, .mono = true, .tnum = true }, 0, .none, false);
    defer line.deinit();
    for (tokens) |token| {
        const start = std.mem.find(u8, text, token[0]) orelse return error.MissingToken;
        for (line.cells.items) |*cell| {
            if (cell.start >= start and cell.start < start + token[0].len) cell.color = token[1];
        }
    }
    try line.emitGlyphs(&reference, 0, 0, @splat(0));
    _ = try glyphRunBounds(c.scene, &reference, text, null, true);
}

fn glyphRunBounds(page: *ui.scene.Scene, reference: *ui.scene.Scene, text: m.Str, area: ?w.Rect, check_colors: bool) !w.Rect {
    const want = reference.items.items;
    try t.expect(want.len > 0);
    for (page.items.items, 0..) |_, start| {
        if (start + want.len > page.items.items.len) break;
        const run = page.items.items[start..][0..want.len];
        if (area) |r| {
            const q = run[0].i.rect;
            if (q[0] < r.x or q[0] >= r.right() or q[1] < r.y or q[1] >= r.bottom()) continue;
        }
        for (run, want) |actual, expected| {
            if (actual.classes != expected.classes or !std.meta.eql(actual.i.uv, expected.i.uv)) break;
            if (check_colors and expected.i.color[3] != 0 and !std.meta.eql(actual.i.color, expected.i.color)) break;
        } else {
            var ink = rect(0, 0, 0, 0);
            for (run) |item| {
                const q = item.i.rect;
                ink = ink.united(rect(q[0], q[1], q[2], q[3]));
            }
            return ink;
        }
    }
    std.debug.print("Missing rendered label '{s}'\n", .{text});
    return error.MissingLabel;
}

const cli_fixture = m.protocol.CliTerminalCapabilities{
    .config = .{ .host = "builtin", .shell = "nushell", .program_resume = false, .tern_path = "C:/Tern/tern.exe" },
    .hosts = &.{
        .{ .id = "builtin", .name = "Built-in terminal", .name_zh = "内置终端", .available = true },
        .{ .id = "tern", .name = "Tern", .name_zh = "Tern 持久化终端", .available = true, .path = "C:/Tern/tern.exe" },
        .{ .id = "wezterm", .name = "WezTerm" },
        .{ .id = "custom", .name = "Custom", .name_zh = "自定义托管终端程序" },
    },
    .shells = &.{
        .{ .id = "auto", .name = "System default", .name_zh = "系统默认", .path = "powershell.exe", .available = true },
        .{ .id = "nushell", .name = "Nushell (nu)", .path = "C:/tools/nu.exe", .available = true },
        .{ .id = "custom", .name = "Custom shell" },
    },
    .launch_preview = "[Built-in terminal] Nushell (nu) (C:/tools/nu.exe)",
};
test "CLI capabilities, custom fields, command preview and terminal transparency" {
    const a = try Tester.init(t.allocator, 1600, 1000, true);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.prefs.Language = "zh";
    var prefs = try m.protocol.parse(@import("app").prefs.Prefs, t.allocator,
        \\{"TerminalAppearance":{"BackgroundTransparency":{"Set":true,"Value":81},"ANSI":[17],"Foreground":{"R":99},"CursorShape":2,"FutureFlag":true}}
    );
    defer prefs.deinit();
    h.s.prefs.TerminalAppearance = prefs.value.TerminalAppearance;
    h.s.show(.cli_terminal);
    a.setView(Harness.paint, &h);
    try a.frame();
    for ([_]m.Str{ "builtin", "tern", "wt", "wezterm", "alacritty", "powershell", "custom" }) |key|
        _ = try bounds(a, m.keyed(m.id("cli.host"), key));
    for ([_]m.Str{ "auto", "pwsh", "powershell", "git-bash", "cmd", "wsl", "nushell", "custom" }) |key|
        _ = try bounds(a, m.keyed(m.id("cli.shell"), key));
    h.s.data.cli_capabilities = cli_fixture;
    try a.frame();
    try expectLabel(a, cli_fixture.launch_preview, .{ .mono = true, .px = 12 });
    try expectLabel(a, "C:/tools/nu.exe", .{ .mono = true, .px = 12 });
    try click(a, m.id("cli.refresh"));
    try t.expect(h.last.? == .refresh_cli_terminal);
    try click(a, m.keyed(m.id("cli.host"), "wezterm"));
    try t.expect(h.last == null);
    try click(a, m.keyed(m.id("cli.host"), "tern"));
    try t.expectEqualStrings("tern", h.last.?.save_cli_terminal.host);
    try click(a, m.keyed(m.id("cli.shell"), "auto"));
    var saved = h.last.?.save_cli_terminal;
    try t.expectEqualStrings("auto", saved.shell);
    try t.expectEqualStrings("tern", saved.host);
    try t.expectEqual(false, saved.program_resume);
    try t.expectEqualStrings(cli_fixture.config.tern_path, saved.tern_path);
    try click(a, m.keyed(m.id("cli.host"), "custom"));
    const custom = m.id("cli.custom.host");
    try click(a, w.childId(custom, 0));
    try a.textInput("my-terminal.exe");
    try a.frame();
    try click(a, w.childId(custom, 1));
    try a.textInput("--shell {shell}");
    try a.frame();
    try click(a, w.childId(custom, 2));
    saved = h.last.?.save_cli_terminal;
    try t.expectEqualStrings("my-terminal.exe", saved.custom_host_path);
    try t.expectEqualStrings("--shell {shell}", saved.custom_host_args);
    try click(a, m.id("cli.reset"));
    try t.expectEqualStrings("my-terminal.exe", h.last.?.save_cli_terminal.custom_host_path);
    try t.expectEqualStrings("builtin", h.last.?.save_cli_terminal.host);
    try t.expectEqualStrings("auto", h.last.?.save_cli_terminal.shell);
    try click(a, m.id("cli.appearance"));
    try t.expect(h.s.terminal_appearance_open);
    const slider = m.id("terminal.transparency");
    const track = try bounds(a, slider);
    try expectNumber(a, "81%", 12, .semibold, rect(track.right(), track.y, 50, track.h));
    try t.expect(a.ctx.layout.setFocus(slider));
    try a.keyDown(.right, .{});
    try a.frame();
    try t.expectEqual(@as(u8, 82), h.last.?.set_terminal.background_transparency.?);
    try h.last.?.set_terminal.apply(&prefs.value, prefs.arena.allocator());
    const json = prefs.value.TerminalAppearance.?.object;
    try t.expectEqual(@as(i64, 82), json.get("BackgroundTransparency").?.object.get("Value").?.integer);
    try t.expectEqual(@as(i64, 17), json.get("ANSI").?.array.items[0].integer);
    try t.expectEqual(@as(i64, 99), json.get("Foreground").?.object.get("R").?.integer);
    try t.expectEqual(@as(i64, 2), json.get("CursorShape").?.integer);
    try t.expect(json.get("FutureFlag").?.bool);
    for ([_]w.Key{ .home, .end }, [_]u8{ 0, 100 }) |key, percent| {
        try a.keyDown(key, .{});
        try a.frame();
        try t.expectEqual(percent, h.last.?.set_terminal.background_transparency.?);
    }
}

test "custom provider creation, protocol, save, and deletion" {
    const a = try Tester.init(t.allocator, 1400, 900, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.model_providers);
    h.s.data.runtimes = &.{};
    h.s.data.settings.model_providers = &.{.{ .id = "custom-1", .name = "Local" }};
    a.setView(Harness.paint, &h);
    try a.frame();
    for (@import("tabs_general.zig").runtime_ids) |rid| _ = try bounds(a, studio.providerId(rid, true));
    try click(a, m.id("provider.add"));
    const pid = studio.providerId("custom-2", false);
    try click(a, w.childId(pid, 6));
    try a.textInput("Test provider");
    try a.frame();
    try click(a, w.childId(pid, 7));
    try click(a, w.childId(w.childId(pid, 7), 2));
    try click(a, w.childId(pid, 1));
    try a.textInput("https://provider.test");
    try a.frame();
    try click(a, w.childId(pid, 5));
    const cfg = h.last.?.provider_save;
    try t.expectEqualStrings("custom-2", cfg.id);
    try t.expectEqualStrings("Test provider", cfg.name);
    try t.expectEqualStrings("anthropic-messages", cfg.api);
    try t.expectEqualStrings("https://provider.test", cfg.base_url);
    try t.expect(cfg.enabled);
    h.s.data.settings.model_providers = &.{.{ .id = "custom-2", .name = "Test provider", .api = "anthropic-messages", .base_url = "https://provider.test" }};
    try a.frame();
    try click(a, w.childId(pid, 8));
    try t.expectEqualStrings("custom-2", h.last.?.provider_delete);
}

test "Model Studio paints advertised localized efforts and context, and selects the canonical runtime" {
    const a = try Tester.init(t.allocator, 1440, 900, true);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.prefs.Language = "zh";
    h.s.show(.model_providers);
    a.setView(Harness.paint, &h);
    try a.frame();
    const pid = studio.providerId("agy", true);
    try click(a, pid);
    const mid = studio.modelId(pid, "neon");
    try click(a, mid);
    try a.advance(300);
    try expectLabel(a, "Gemini 4 Neon", .{ .weight = .semibold, .px = 13.5 });
    try expectLabel(a, "1M", .{ .weight = .medium, .px = 10.5 });
    try expectLabel(a, "极高", .{ .weight = .medium, .px = 11.5 });
    try click(a, w.childId(mid, 1));
    // Let the 240ms dropdown enter & item stagger finish before asserting settled text runs.
    try a.advance(400);
    for ([_]m.Str{ "低", "中", "高", "极高", "最大", "极致" }) |effort| try expectLabel(a, effort, .{ .px = 13 });
    try click(a, w.childId(w.childId(mid, 2), 5));
    try t.expectEqualStrings("ultra", h.last.?.select_model_default.effort);
    try t.expectEqualStrings("agy", h.last.?.select_model_default.provider);
    try a.frame();
    const track = m.keyed(m.keyed(m.id("catalog.effort"), "agy"), "neon");
    try click(a, w.childId(track, 2));
    try t.expectEqualStrings("medium", h.last.?.select_model_default.effort);
    try t.expectEqualStrings("neon", h.last.?.select_model_default.model);
    try t.expectEqualStrings("agy", h.last.?.select_model_default.provider);
}

test "native default goes to Codex even when a custom provider also claims that ID" {
    const a = try Tester.init(t.allocator, 1280, 820, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.data.settings.model_providers = &.{.{ .id = "Codex", .name = "Custom Codex" }};
    h.s.data.runtimes = &.{
        .{ .ID = "agy", .Name = "Codex", .Models = &.{.{ .id = "alias/gpt", .resolved_id = "gpt", .custom_provider_id = "Codex" }} },
        .{ .ID = "codex", .Name = "Other display name", .Models = &.{.{ .id = "gpt" }} },
    };
    h.s.show(.model_providers);
    a.setView(Harness.paint, &h);
    try a.frame();
    try click(a, studio.modelId(studio.providerId("codex", true), "gpt"));
    try t.expectEqualStrings("codex", h.last.?.runtime_set_default.runtime);
    try t.expectEqualStrings("gpt", h.last.?.runtime_set_default.model);
}

test "compact CLI cards and provider creation remain reachable" {
    const a = try Tester.init(t.allocator, 530, 760, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.cli_terminal);
    a.setView(Harness.paint, &h);
    try a.frame();
    const left = try bounds(a, m.keyed(m.id("cli.host"), "builtin"));
    const next = try bounds(a, m.keyed(m.id("cli.host"), "tern"));
    try t.expectEqual(left.x, next.x);
    try t.expect(next.y >= left.bottom());
    try click(a, m.id("cli.appearance"));
    _ = try bounds(a, m.id("terminal.transparency"));
    try click(a, m.id("cli.refresh"));
    try t.expect(h.last.? == .refresh_cli_terminal);
    try click(a, modal.tabId(.model_providers));
    try a.advance(240);
    try click(a, m.id("provider.header.add"));
    try a.frame();
    try click(a, w.childId(studio.providerId("custom-1", false), 6));
    try a.textInput("Narrow provider");
    try a.frame();
    try click(a, w.childId(studio.providerId("custom-1", false), 5));
    try t.expectEqualStrings("Narrow provider", h.last.?.provider_save.name);
}

fn pixel(a: *Tester, bytes: []const u8, x: f32, y: f32) [3]u8 {
    const offset = (@as(usize, @intFromFloat(y)) * a.width + @as(usize, @intFromFloat(x))) * 4;
    return .{ bytes[offset + 2], bytes[offset + 1], bytes[offset] };
}

fn distance(left: [3]u8, right: [3]u8) u8 {
    var delta: u8 = 0;
    for (left, right) |a, b| delta = @max(delta, @max(a, b) - @min(a, b));
    return delta;
}

fn rgb(color: w.Color) [3]u8 {
    var result: [3]u8 = undefined;
    for (&result, color[0..3]) |*channel, v| channel.* = @intFromFloat(@round(255 * v));
    return result;
}

fn expectRtx(a: *Tester) !void {
    const stats = a.lastStats();
    try t.expect(std.mem.sliceTo(&stats.adapter_name, 0).len > 0);
    try t.expect(a.frame_ns > 0);
}

fn expectIdle(a: *Tester) !void {
    for (0..90) |_| try a.advance(16);
    try t.expect(!a.frameRequested());
    try t.expectEqual(ui.scene.Mode.unchanged, a.mode);
    try t.expectEqual(@as(u32, 0), a.lastStats().draw_calls);
}

test "RTX 5070 Appearance renders split Atelier windows, liquid theme chips, wallpaper artwork and live percentages" {
    const a = try Tester.init(t.allocator, 1600, 1000, true);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.prefs.Appearance = ""; // Legacy unset mode follows the host.
    try t.expect(h.s.appearancePalette(true).dark and !h.s.appearancePalette(false).dark);
    a.ctx.wallpaper_visible = true;
    h.s.show(.appearance);
    a.setView(Harness.paint, &h);
    try a.frame();
    try expectRtx(a);
    const pixels = try a.readbackBGRA(t.allocator);
    defer t.allocator.free(pixels);
    var windows: [3]w.Rect = undefined;
    for (&windows, [_]m.Str{ "System", "Light", "Dark" }, 0..) |*r, name, i| {
        r.* = try bounds(a, w.childId(m.id("appearance.mode"), i));
        try t.expectEqual(@as(f32, 152), r.w);
        try expectLabel(a, name, .{ .px = 12, .weight = .medium });
        const frame = a.ctx.pixels(rect(r.x, r.y, r.w, 84));
        for (a.ctx.scene.items.items) |item| {
            if (item.i.params[2] == 4 and item.stops_len >= 2 and @abs(item.i.rect[0] - frame[0]) < 0.01 and @abs(item.i.rect[3] - frame[3]) < 0.01) break;
        } else return error.MissingMiniatureBackdrop;
    }
    for ([_]f32{ 24, 100 }) |x| {
        var samples: [3][3]u8 = undefined;
        for (&samples, windows) |*sample, r| sample.* = pixel(a, pixels, r.x + x, r.y + 59);
        try t.expect(distance(samples[1], samples[2]) > 100);
        try t.expect(distance(samples[0], samples[if (x < 76) @as(usize, 1) else 2]) < 5);
    }
    const light = windows[1];
    try t.expect(distance(pixel(a, pixels, light.x + 122, light.y + 13), pixel(a, pixels, light.x + 122, light.y + 25)) > 0);
    for (@import("tabs_general.zig").presets, 0..) |preset, i| {
        const chip = try bounds(a, w.childId(m.id("theme"), i));
        const pal = ui.theme.palette(preset, a.ctx.palette.dark);
        const sidebar = ui.theme.mix(pal.canvas, pal.sidebar, pal.sidebar[3]);
        try t.expect(distance(pixel(a, pixels, chip.x + 15, chip.y + 18), rgb(sidebar)) < 7);
        try t.expect(distance(pixel(a, pixels, chip.x + 22, chip.y + 18), rgb(ui.theme.hex(([_]u24{ 0x24b3a2, 0x8b5cf6, 0x2f2f2f })[i]))) < 7);
        const gradient = for (a.ctx.scene.items.items) |item| {
            if (item.stops_len == 3 and item.i.params[2] == 4 and std.meta.eql(item.i.rect, a.ctx.pixels(chip))) break true;
        } else false;
        try t.expectEqual(i == 0, gradient);
    }
    for ([_]m.Str{ "None", "Alpine Dusk", "Prism Waves", "Starlight", "Add" }, 0..) |name, i| {
        const tile = try bounds(a, w.childId(m.id("wallpaper"), i));
        try t.expectEqual(@as(f32, 50), tile.h);
        try expectLabel(a, name, .{ .px = 10.5, .weight = .medium });
        if (i > 0 and i < 4) {
            var contrast: u8 = 0;
            const sky = pixel(a, pixels, tile.x + 8, tile.y + 5);
            for (0..10) |x| for (0..5) |y| {
                contrast = @max(contrast, distance(sky, pixel(a, pixels, tile.x + 6 + 7 * ui.scene.number(x), tile.y + 4 + 10 * ui.scene.number(y))));
            };
            try t.expect(contrast > 55);
            const q = a.ctx.pixels(rect(tile.x, tile.y, tile.w, 50));
            for (a.ctx.scene.items.items) |item| {
                if (std.meta.eql(item.i.rect, q) and item.stops_len >= 4) break;
            } else return error.MissingScenicGradient;
        }
    }
    const glass = try bounds(a, m.id("glass"));
    const badge = rect(glass.right(), glass.y, 50, glass.h);
    try expectNumber(a, "60%", 12, .semibold, badge);
    try t.expect(a.ctx.layout.setFocus(m.id("glass")));
    try a.keyDown(.right, .{});
    try a.advance(16);
    try t.expectEqual(@as(u8, 65), h.last.?.set_glass_transparency);
    try expectNumber(a, "65%", 12, .semibold, badge);
    // Wallpaper blur/clarity tuning sliders only appear when a wallpaper is active.
    try t.expectError(error.ControlNotVisible, bounds(a, m.id("blur")));
    try t.expectError(error.ControlNotVisible, bounds(a, m.id("clarity")));
    // Verify glass slider live swatch before scrolling down
    {
        const slider = try bounds(a, m.id("glass"));
        const swatch = rect(slider.x - 76, slider.y - 2, 68, 30);
        try t.expectEqual(@as(f32, 156), slider.w);
        for (a.ctx.scene.items.items) |item| {
            if (std.meta.eql(item.i.rect, a.ctx.pixels(swatch))) break;
        } else return error.MissingLiveSwatch;
        try t.expect(a.ctx.layout.setFocus(m.id("glass")));
        try a.keyDown(.home, .{});
        try a.frame();
        const low = try a.readbackBGRA(t.allocator);
        defer t.allocator.free(low);
        try a.keyDown(.end, .{});
        try a.frame();
        const high = try a.readbackBGRA(t.allocator);
        defer t.allocator.free(high);
        var changed: usize = 0;
        for (0..10) |x| for (0..5) |y| {
            const sx = swatch.x + 4 + 4 * ui.scene.number(x);
            const sy = swatch.y + 4 + 4 * ui.scene.number(y);
            if (distance(pixel(a, low, sx, sy), pixel(a, high, sx, sy)) > 8) changed += 1;
        };
        try t.expect(changed >= 5);
    }
    try click(a, w.childId(m.id("wallpaper"), 4));
    try t.expect(h.last.? == .choose_wallpaper_file);
    try click(a, w.childId(m.id("wallpaper"), 2));
    try t.expectEqualStrings("preset:prism-waves", h.last.?.set_wallpaper);
    const page = try bounds(a, w.childId(m.id("settings.page"), 0));
    try a.wheel(page.x + 20, page.y + 30, 320);
    try a.frame();
    for ([_]m.Str{ "blur", "clarity" }) |name| {
        const slider = try bounds(a, m.id(name));
        const swatch = rect(slider.x - 76, slider.y - 2, 68, 30);
        try t.expectEqual(@as(f32, 156), slider.w);
        for (a.ctx.scene.items.items) |item| {
            if (std.meta.eql(item.i.rect, a.ctx.pixels(swatch))) break;
        } else return error.MissingLiveSwatch;
        try t.expect(a.ctx.layout.setFocus(m.id(name)));
        try a.keyDown(.home, .{});
        try a.frame();
        const low = try a.readbackBGRA(t.allocator);
        defer t.allocator.free(low);
        try a.keyDown(.end, .{});
        try a.frame();
        const high = try a.readbackBGRA(t.allocator);
        defer t.allocator.free(high);
        var changed: usize = 0;
        for (0..10) |x| for (0..5) |y| {
            const sx = swatch.x + 4 + 4 * ui.scene.number(x);
            const sy = swatch.y + 4 + 4 * ui.scene.number(y);
            if (distance(pixel(a, low, sx, sy), pixel(a, high, sx, sy)) > 8) changed += 1;
        };
        try t.expect(changed >= 5);
    }
    try a.wheel(page.x + 20, page.y + 30, 2200);
    try a.frame();
    try click(a, w.childId(m.id("diff.split"), 1));
    try t.expect(h.last.?.set_diff_split and h.s.prefs.DiffSplit);
    try click(a, w.childId(m.id("diff.split"), 0));
    try t.expect(!h.last.?.set_diff_split and !h.s.prefs.DiffSplit);
    for (0..220) |_| try a.advance(16);
    try expectIdle(a);
}

test "Model Studio keeps its full-height split, pinned rail action, and independent search and filters" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.model_providers);
    var configs: [24]m.protocol.ProviderConfig = undefined;
    for (&configs, 0..) |*cfg, i| {
        const cfg_name = try std.fmt.allocPrint(t.allocator, "custom-{d}", .{i});
        cfg.* = .{ .name = cfg_name, .id = cfg_name };
    }
    defer for (&configs) |cfg| t.allocator.free(cfg.id);
    h.s.data.settings.model_providers = &configs;
    h.s.data.runtimes = &.{.{ .ID = "codex", .Models = &.{ .{ .id = "logic", .efforts = &.{"high"} }, .{ .id = "image", .input_images = true }, .{ .id = "tools", .tool_calling = true }, .{ .id = "long", .context_window = .{ .max = 1_000_000 } } } }};
    a.setView(Harness.paint, &h);
    try a.frame();
    const list = try bounds(a, m.id("provider.list"));
    const stage = try bounds(a, m.id("model.stage"));
    const add = try bounds(a, m.id("provider.add"));
    const page = try bounds(a, w.childId(m.id("settings.page"), @backingInt(m.SettingsTab.model_providers)));
    try t.expectEqual(@as(f32, 224), list.w + 16);
    try t.expectApproxEqAbs(@as(f32, 980), stage.right() - list.x + 8, 0.01);
    try t.expectApproxEqAbs(page.bottom() - 24, stage.bottom(), 0.01);
    try t.expectApproxEqAbs(stage.bottom(), add.bottom() + 1, 0.01);
    try a.wheel(list.x + 12, list.y + 80, 900);
    try a.frame();
    try t.expect(h.s.provider_scroll.offset > 0);
    try t.expectEqual(@as(f32, 0), h.s.model_scroll.offset);
    try t.expectEqual(@as(f32, 0), h.s.pages[@backingInt(m.SettingsTab.model_providers)].offset);
    try t.expectEqual(add, try bounds(a, m.id("provider.add")));
    try click(a, m.id("provider.search"));
    try a.textInput("custom-23");
    try a.frame();
    try a.frame();
    _ = try bounds(a, studio.providerId("custom-23", false));
    try t.expectError(error.ControlNotVisible, bounds(a, studio.providerId("custom-0", false)));
    const codex = studio.providerId("codex", true);
    for ([_]m.Str{ "logic", "image", "tools", "long" }, 1..) |name, i| {
        try click(a, w.childId(m.id("models.capability"), i));
        _ = try bounds(a, studio.modelId(codex, name));
        try t.expectError(error.ControlNotVisible, bounds(a, studio.modelId(codex, if (i == 1) "image" else "logic")));
    }
    try click(a, w.childId(m.id("models.capability"), 0));
    try click(a, m.id("model.search"));
    try a.textInput("logic");
    try a.frame();
    _ = try bounds(a, studio.modelId(codex, "logic"));
    try t.expectError(error.ControlNotVisible, bounds(a, studio.modelId(codex, "long")));
}

test "About actions and daemon-backed appearance preferences emit typed intents" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.prefs.Language = "zh";
    h.s.show(.about);
    a.setView(Harness.paint, &h);
    try a.frame();
    try expectLabel(a, "Kephal Desktop", .{ .px = 15, .weight = w.numericWeight(650) });
    try expectLabel(a, h.s.data.daemon.?.Version, .{ .px = 11.5, .mono = true, .weight = w.numericWeight(560) });
    try click(a, m.id("about.releases"));
    try t.expect(h.last.? == .open_releases);
    try click(a, m.id("about.check"));
    try t.expect(h.last.? == .check_updates);
    h.s.data.daemon.?.ActiveRuns = 1;
    try click(a, m.id("daemon.restart"));
    try t.expect(h.s.confirm_restart and h.last == null);
    try click(a, m.id("restart.cancel"));
    try click(a, modal.tabId(.appearance));
    const page = try bounds(a, w.childId(m.id("settings.page"), 0));
    try a.wheel(page.x + 20, page.y + 60, 4000);
    try a.frame();
    try click(a, m.id("title.enabled"));
    try t.expect(h.last.?.set_title_generator.disabled);
    try click(a, m.id("title.model"));
    try click(a, w.childId(m.id("title.model"), 1));
    try t.expectEqualStrings("codex", h.last.?.set_title_generator.runtime);
    try t.expectEqualStrings("gpt", h.last.?.set_title_generator.model);
    try click(a, m.id("notify.test"));
    try t.expect(h.last.? == .test_notification);
    try click(a, w.childId(m.id("notifications"), 3));
    try t.expect(h.last.?.set_notifications.mute_sound);
    try click(a, m.id("notify.enabled"));
    try t.expect(h.last.?.set_notifications.disable_all and h.last.?.set_notifications.mute_sound);
}

test "RTX 5070 Agents have a compact runtime strip and segmented thinking levels that save canonical defaults" {
    const a = try Tester.init(t.allocator, 1600, 1000, true);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    var config = try m.protocol.parse(m.protocol.Settings, t.allocator,
        \\{"runtimes":{"agy":{"model":"neon","effort":"medium"}}}
    );
    defer config.deinit();
    h.s.data.settings = config.value;
    var runtime_alias = data.runtimes[1];
    runtime_alias.ID = "Antigravity";
    h.s.data.runtimes = (&runtime_alias)[0..1];
    h.s.prefs.Language = "zh";
    h.active = true;
    h.s.show(.agents);
    a.setView(Harness.paint, &h);
    try a.frame();
    try expectRtx(a);
    try click(a, m.id("runtime.refresh"));
    try t.expect(h.last.? == .refresh_runtimes);
    const first = try bounds(a, w.childId(m.id("agents"), 0));
    for (0..@import("tabs_general.zig").runtime_ids.len) |i| {
        const card = try bounds(a, w.childId(m.id("agents"), i));
        try t.expectEqual(@as(f32, 56), card.h);
        try t.expectEqual(first.y, card.y);
    }
    for (a.ctx.scene.items.items) |item| {
        const q = item.i.rect;
        if (q[0] >= first.x and q[0] < first.x + 1040 and q[1] >= first.bottom() and q[1] < first.bottom() + 16)
            try t.expect(q[3] != 20);
    }
    const path = try bounds(a, m.id("runtime.install"));
    try t.expect(path.w < 100);
    // Codex has no probe in this fixture and still offers the fallback levels.
    _ = try bounds(a, w.childId(m.keyed(m.id("runtime.effort"), "codex"), 4));
    try click(a, w.childId(m.id("agents"), 5));
    try a.advance(250);
    try t.expectEqual(5, h.s.runtime_index);
    _ = try bounds(a, m.id("runtime.install"));
    try click(a, w.childId(m.id("agents"), 1));
    try a.advance(250);
    try expectLabel(a, "思考等级", .{ .px = 13.5, .weight = .medium });
    for ([_]m.Str{ "默认", "低", "中", "高", "极高", "最大", "极致" }) |name|
        try expectLabel(a, name, .{ .px = 12, .weight = .medium });
    const key = m.keyed(m.id("runtime.effort"), "agy");
    try click(a, w.childId(key, 6));
    const tick = h.last.?.runtime_set_default;
    try t.expectEqualStrings("agy", tick.runtime);
    try t.expectEqualStrings("neon", tick.model);
    try t.expectEqualStrings("ultra", tick.effort);
    try a.frame();
    try expectLabel(a, "以最大推理深度自动分派任务。", .{ .px = 12 });
    const low = try bounds(a, w.childId(key, 0));
    const ultra = try bounds(a, w.childId(key, 6));
    try t.expect(ultra.right() <= a.ctx.viewport.right() and ultra.y == low.y);
    try click(a, w.childId(key, 3));
    try t.expectEqualStrings("high", h.last.?.runtime_set_default.effort);
    try a.frame();
    try expectLabel(a, "深入推理，适合架构设计与跨文件重构。", .{ .px = 12 });
    try t.expect(a.ctx.layout.setFocus(w.childId(key, 3)));
    try a.keyDown(.right, .{});
    try a.frame();
    try t.expectEqualStrings("xhigh", h.last.?.runtime_set_default.effort);
    try click(a, m.id("runtime.default"));
    try t.expect(h.last.?.runtime_set_default.make_default);
    try expectIdle(a);
}

test "Usage merges provider quotas into logged-in runtime cards and hides empty runtimes" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.data.runtimes = &.{
        .{ .ID = "codex", .Account = .{ .logged_in = true } },
        .{ .ID = "agy", .Account = .{ .logged_in = true } },
        .{ .ID = "claude", .Account = .{ .logged_in = true } },
        .{ .ID = "dim", .Account = .{ .logged_in = true } },
        .{ .ID = "pi", .Account = .{ .logged_in = true } },
    };
    h.s.data.quotas = &.{};
    h.s.show(.usage);
    a.setView(Harness.paint, &h);
    try a.frame();
    for (0..30) |_| try a.advance(16);
    for ([_]m.Str{ "Codex", "AGY", "Claude Code", "DimAgent", "pi" }) |name| try expectLabel(a, name, .{ .px = 13.5, .weight = w.numericWeight(650) });

    h.s.data.quotas = &.{
        .{ .provider_id = "CODEX", .plan = "Plus", .quota = .{ .reset_credits = 1, .buckets = &.{.{ .label = "Requests", .used_percent = 20 }} } },
        .{ .provider_id = "Antigravity", .balance = "40 credits", .balance_sub = "Prepaid", .quota = .{ .buckets = &.{.{ .label = "Daily", .used_percent = 40 }} } },
        .{ .provider_id = "claude", .@"error" = "Refresh delayed", .quota = .{ .buckets = &.{.{ .label = "Weekly", .used_percent = 60 }} } },
    };
    h.s.data.usage_stats = .{ .by_runtime = &.{
        .{ .runtime = "codex", .total_tokens = 3 },
        .{ .runtime = "agy", .total_tokens = 2 },
        .{ .runtime = "claude", .total_tokens = 1 },
    } };
    for (0..30) |_| try a.advance(16);

    const scene = a.ctx.scene;
    var tracks: usize = 0;
    var fills: usize = 0;
    const remaining_pct = [_]f32{ 80, 60, 40 };
    for (scene.items.items) |item| {
        if (item.i.params[2] != 6 or item.stops_len != 4) continue;
        const end = scene.stops.items[item.stops_start + 1].at;
        if (end == 0.75) {
            tracks += 1;
        } else {
            try t.expect(fills < remaining_pct.len);
            try t.expectApproxEqAbs(remaining_pct[fills] * 0.0075, end, 0.0001);
            fills += 1;
        }
    }
    try t.expectEqual(@as(usize, 3), tracks);
    try t.expectEqual(@as(usize, 3), fills);
    const heading = try labelBounds(a, "Quota overview", .{ .px = 14.5, .weight = w.numericWeight(640) }, null);
    _ = try labelBounds(a, "3", .{ .px = 10.5, .mono = true, .weight = w.numericWeight(540) }, rect(heading.right(), heading.y - 6, 40, 24));
    for ([_]m.Str{ "Codex", "AGY", "Claude Code" }) |name| try expectLabel(a, name, .{ .px = 13.5, .weight = w.numericWeight(650) });
    for ([_]m.Str{ "Requests", "24h", "7d" }) |label| try expectLabel(a, label, .{ .px = 10.5 });
    try expectLabel(a, "Plus", .{ .px = 11 });
    try expectLabel(a, "40 credits", .{ .px = 10.5, .weight = .medium });
    for ([_]m.Str{ "Prepaid", "Refresh delayed" }) |note| try expectLabel(a, note, .{ .px = 11.5 });
    try expectLabel(a, "Agent composition", .{ .px = 13.5, .weight = w.numericWeight(650) });
    for ([_]m.Str{ "Codex", "AGY", "Claude Code" }) |name| try expectLabel(a, name, .{ .px = 12.5, .weight = w.numericWeight(580) });
    try click(a, m.id("usage.reset"));
    try t.expect(h.s.confirm_reset_open and h.last == null);
    try click(a, m.id("usage.reset.confirm"));
    try t.expect(h.last.? == .reset_codex_quota_card);
    try t.expect(h.last.?.reset_codex_quota_card.idempotency_key.len > 0);
}

test "RTX 5070 Usage renders quota dials, a seven-day reset schedule, telemetry cards and compact bars" {
    const a = try Tester.init(t.allocator, 1600, 1000, true);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.prefs.Language = "zh";
    const now = std.Io.Clock.real.now(t.io).toSeconds();
    h.s.data.runtimes = &.{.{ .ID = "codex", .Account = .{ .plan = "Plus" }, .Quota = .{ .reset_credits = 1, .buckets = &.{
        .{ .window_minutes = 300, .used_percent = 32, .resets_at = now + 2 * 86400 },
        .{ .window_minutes = 10080, .used_percent = 50, .resets_at = now + 86400 },
        .{ .window_minutes = 43200, .used_percent = 25 },
    } } }};
    h.s.data.quotas = &.{
        .{ .provider_id = "agy", .provider_name = "Antigravity", .plan = "Pro", .quota = .{ .buckets = &.{.{ .label = "Daily", .used_percent = 80 }} } },
        .{ .provider_id = "claude", .provider_name = "Claude", .quota = .{ .buckets = &.{.{ .label = "Tokens", .used_percent = 81 }} } },
    };
    h.s.data.usage_stats = .{ .total_tokens = 12345, .input_tokens = 4000, .output_tokens = 2000, .cache_read_tokens = 6345, .completed_runs = 30, .avg_tok_per_sec = 42.5, .projects = 3 };
    h.s.show(.usage);
    a.setView(Harness.paint, &h);
    try a.frame();
    try expectRtx(a);
    for (0..30) |_| try a.advance(16);
    const bytes = try a.readbackBGRA(t.allocator);
    defer t.allocator.free(bytes);
    const pal = h.s.appearancePalette(false);
    try expectLabel(a, "配额驾驶舱", .{ .px = 14.5, .weight = w.numericWeight(640) });
    try expectLabel(a, "恢复周期日程", .{ .px = 14.5, .weight = w.numericWeight(640) });
    try expectLabel(a, "可用 1 次", .{ .px = 10.5, .weight = .medium });
    const labels = [_]m.Str{ "68%", "50%", "75%", "20%", "19%" };
    const percents = [_]f32{ 68, 50, 75, 20, 19 };
    const inks = [_]w.Color{ pal.success, pal.success, pal.success, pal.warning, pal.danger };
    const scene = a.ctx.scene;
    var gauges: usize = 0;
    var tracks: usize = 0;
    for (scene.items.items) |item| {
        if (item.i.params[2] != 6 or item.stops_len != 4) continue;
        const stops = scene.stops.items[item.stops_start..][0..4];
        if (stops[1].at == 0.75) {
            tracks += 1;
            continue;
        }
        try t.expect(gauges < labels.len);
        const small = gauges < 3;
        const diameter: f32 = if (small) 74 else 96;
        const q = item.i.rect;
        const gauge = rect(q[0], q[1], q[2], q[3]);
        try t.expectEqual(diameter - 3, gauge.w); // Arc has a 1.5 DIP inset on each side.
        try t.expectEqual(gauge.w, gauge.h);
        try t.expectEqual(inks[gauges], stops[0].color);
        try t.expectApproxEqAbs(percents[gauges] * 0.0075, stops[1].at, 0.0001);
        try expectNumber(a, labels[gauges], if (small) 15.5 else 19, .bold, gauge);
        try t.expect(distance(pixel(a, bytes, gauge.x + 2.5, gauge.y + gauge.h / 2), rgb(inks[gauges])) < 8);
        try t.expect(distance(pixel(a, bytes, gauge.x + gauge.w / 2, gauge.bottom() - 2.5), rgb(inks[gauges])) > 30);
        gauges += 1;
    }
    try t.expectEqual(labels.len, gauges);
    try t.expectEqual(gauges, tracks);

    const day_id = m.id("usage.schedule.day");
    const today = try bounds(a, w.childId(day_id, 0));
    var last = today;
    for (1..7) |i| {
        const day = try bounds(a, w.childId(day_id, i));
        try t.expectEqual(today.y, day.y);
        try t.expectApproxEqAbs(today.w, day.w, 0.01);
        try t.expect(day.x > last.right());
        last = day;
    }
    try t.expectError(error.ControlNotVisible, bounds(a, w.childId(day_id, 7)));
    const weekly = try labelBounds(a, "周额度", .{ .px = 12, .weight = .medium }, null);
    const rolling = try labelBounds(a, "5h 窗口", .{ .px = 12, .weight = .medium }, null);
    try t.expect(weekly.y > today.bottom() and rolling.y > weekly.bottom());
    const titles = [_]m.Str{ "累计令牌", "已完成回合", "平均速率", "活跃项目" };
    const values = [_]m.Str{ "1.23万", "30", "42.5 tok/s", "3" };
    var prev_x: f32 = 0;
    for (titles, values) |title, value| {
        const heading = try labelBounds(a, title, .{ .px = 11.5, .weight = w.numericWeight(540) }, null);
        try t.expect(heading.x > prev_x);
        try expectNumber(a, value, 22, w.numericWeight(680), rect(heading.x - 2, heading.bottom(), 160, 36));
        prev_x = heading.x;
    }
    try click(a, m.id("usage.reset"));
    try t.expect(h.s.confirm_reset_open and h.last == null);
    try click(a, m.id("usage.reset.confirm"));
    try t.expect(h.last.? == .reset_codex_quota_card);
    try click(a, m.id("usage.refresh"));
    try t.expect(h.last.? == .refresh_usage);

    const narrow = try Tester.init(t.allocator, 1080, 1000, false);
    defer narrow.deinit();
    narrow.setView(Harness.paint, &h);
    try narrow.frame();
    const first = try labelBounds(narrow, "Codex", .{ .px = 13.5, .weight = w.numericWeight(650) }, null);
    const second = try labelBounds(narrow, "Antigravity", .{ .px = 13.5, .weight = w.numericWeight(650) }, null);
    const third = try labelBounds(narrow, "Claude", .{ .px = 13.5, .weight = w.numericWeight(650) }, null);
    try t.expectApproxEqAbs(first.y, second.y, 3);
    try t.expect(second.x > first.right() and third.y > first.bottom());
    try t.expectApproxEqAbs(first.x, third.x, 2);

    try click(a, w.childId(m.id("usage.view"), 1));
    try t.expect(h.s.usage_compact);
    const compact = a.ctx.scene;
    const compact_pixels = try a.readbackBGRA(t.allocator);
    defer t.allocator.free(compact_pixels);
    var bars: usize = 0;
    for (compact.items.items, 0..) |item, i| {
        try t.expect(item.i.params[2] != 6 or item.stops_len != 4);
        const q = item.i.rect;
        if (q[3] != 4 or item.classes != 2 or bars >= labels.len or !std.meta.eql(item.i.color, inks[bars])) continue;
        const track = compact.items.items[i - 1].i.rect;
        try t.expectApproxEqAbs(track[2] * percents[bars] / 100, q[2], 0.01);
        try t.expect(distance(pixel(a, compact_pixels, q[0] + q[2] / 2, q[1] + 2), rgb(inks[bars])) < 8);
        try expectNumber(a, labels[bars], 11.5, .semibold, rect(track[0] + track[2], q[1] - 10, 43, 24));
        bars += 1;
    }
    try t.expectEqual(labels.len, bars);
    try click(a, w.childId(m.id("usage.view"), 0));
    try t.expect(!h.s.usage_compact);
    try a.advance(350);
    try a.frame();
    try expectIdle(a);
}

test "Computer Use (cua-driver) console manages driver, permissions, guardrails, and logs at 0 FPS idle" {
    const a = try Tester.init(t.allocator, 1600, 1000, true);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.data.computer = .{
        .config = .{ .enabled = false, .driver_path = "/opt/cua/cua-driver", .disable_auto_check = false },
        .status = .{
            .installed = true,
            .binary_path = "/opt/cua/cua-driver",
            .version = "0.4.1",
            .daemon_running = true,
            .daemon_pid = 4242,
            .permission_state = .{
                .platform = "darwin",
                .required = true,
                .status = "denied",
                .accessibility = "granted",
                .screen_recording = "denied",
                .stale_screen_recording_grant = true,
                .guidance = "Re-enable CuaDriver in System Settings.",
            },
        },
        .update = .{ .current_version = "0.4.1", .latest_version = "0.5.0", .update_available = true },
        .install = .{ .status = "failed", .logs = &.{ "Downloading cua-driver v0.5.0...", "Checksum verified." } },
    };
    h.s.data.computer_tools = &.{ "computer_click", "computer_screenshot" };
    h.s.show(.automation);
    a.setView(Harness.paint, &h);
    try a.frame();
    try expectLabel(a, "Enable desktop automation", .{ .px = 13.5, .weight = .medium });
    try expectLabel(a, "Checksum verified.", .{ .px = 11, .mono = true });
    try click(a, m.id("cua.enabled"));
    try t.expectEqual(true, h.last.?.computer_set_enabled);
    try click(a, m.id("cua.update"));
    try t.expect(h.last.? == .computer_update);
    try click(a, m.id("cua.check_update"));
    try t.expect(h.last.? == .computer_check_update);
    try click(a, m.id("cua.save_config"));
    try t.expectEqualStrings("/opt/cua/cua-driver", h.last.?.computer_set_config.driver_path);
    try click(a, m.id("cua.auto_check"));
    try t.expectEqual(true, h.last.?.computer_set_config.disable_auto_check);
    try click(a, m.id("cua.refresh"));
    try t.expect(h.last.? == .computer_refresh);
    try click(a, w.childId(m.id("cua.grant_perms"), 1));
    try t.expect(h.last.? == .computer_grant_permissions);
    const page = try bounds(a, w.childId(m.id("settings.page"), @backingInt(m.SettingsTab.automation)));
    try a.wheel(page.x + 40, page.y + 80, 300);
    try a.frame();
    try click(a, m.id("cua.list_tools"));
    try t.expect(h.last.? == .computer_list_tools);

    h.s.prefs.Language = "zh";
    try a.wheel(page.x + 40, page.y + 80, 4000);
    try a.frame();
    for ([_]m.Str{ "统一安全入口", "防绕过拦截", "密码与系统热键保护", "人工操作优先" }) |name| {
        const title = try labelBounds(a, name, .{ .px = 13.5, .weight = .medium }, page);
        const actions = rect(page.x + page.w / 2, title.y - 4, page.w / 2, 35);
        _ = try labelBounds(a, "运行中", .{ .px = 10.5, .weight = .medium }, actions);
    }
    // Running install switches button to Cancel
    h.s.data.computer.?.install.status = "running";
    h.s.pages[@backingInt(m.SettingsTab.automation)].offset = 0;
    try a.frame();
    try click(a, m.id("cua.install.cancel"));
    try t.expect(h.last.? == .computer_install_cancel);
    for (0..20) |_| try a.advance(16);
    try expectIdle(a);
}

test "App Updater UI in About tab shows progress, SHA-256 verification, release notes, and preferences" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.data.updater = .{
        .check = .{
            .status = "available",
            .current_version = "0.2.0",
            .channel = "stable",
            .platform = "darwin-arm64",
            .checked_at = "2026-12-09T07:00:00Z",
            .update_available = true,
            .latest = .{
                .tag_name = "v0.3.0",
                .version = "0.3.0",
                .name = "Kephal 0.3.0",
                .body = "## Highlights\n- Native Vulkan 1.3 Settings parity\n- Faster startup",
                .published_at = "2026-12-09",
            },
        },
        .job = .{
            .status = "downloaded",
            .target_version = "0.3.0",
            .downloaded_bytes = 52 * 1024 * 1024,
            .total_bytes = 52 * 1024 * 1024,
            .progress = 1.0,
            .sha256_verified = true,
            .downloaded_path = "/tmp/Kephal-0.3.0.dmg",
            .can_restart = true,
        },
    };
    h.s.show(.about);
    a.setView(Harness.paint, &h);
    try a.frame();
    try expectLabel(a, "SHA-256 verified", .{ .px = 11 });
    try click(a, m.id("about.open"));
    try t.expectEqual(false, h.last.?.updater_open_downloaded.reveal);
    try click(a, m.id("about.reveal"));
    try t.expectEqual(true, h.last.?.updater_open_downloaded.reveal);
    try click(a, m.id("about.restart_install"));
    try t.expect(h.last.? == .restart_backend_daemon);
    // Download state shows Cancel button
    h.s.data.updater.?.job.status = "downloading";
    h.s.data.updater.?.job.can_restart = false;
    h.s.data.updater.?.job.downloaded_path = "";
    try a.frame();
    try click(a, m.id("about.cancel"));
    try t.expect(h.last.? == .updater_cancel);
    // Idle available state shows Download button
    h.s.data.updater.?.job.status = "";
    h.s.data.updater.?.job.total_bytes = 0;
    try a.frame();
    try click(a, m.id("about.download"));
    try t.expectEqualStrings("0.3.0", h.last.?.updater_download);
    const page = try bounds(a, w.childId(m.id("settings.page"), @backingInt(m.SettingsTab.about)));
    try a.wheel(page.x + 30, page.y + 80, 500);
    try a.frame();
    try click(a, m.id("updater.auto_check"));
    try t.expectEqual(true, h.last.?.set_updater_config.disable_auto_check);
    try click(a, m.id("updater.prerelease"));
    try t.expectEqual(true, h.last.?.set_updater_config.include_prerelease);
}

test "Codex Quota Reset confirmation modal selects available reset_cards and preserves persistent nonce" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    const now = std.Io.Clock.real.now(t.io).toSeconds();
    const cards = [_]m.protocol.QuotaResetCredit{
        .{ .id = "card-used", .title = "Redeemed pass", .status = "redeemed", .expires_at = now + 86400 },
        .{ .id = "card-alpha", .title = "Monthly pass A", .status = "available", .expires_at = now + 86400 * 3 },
        .{ .id = "card-beta", .title = "Bonus pass B", .status = "available", .expires_at = now + 86400 * 5 },
    };
    h.s.data.runtimes = &.{.{ .ID = "codex", .Account = .{ .logged_in = true, .plan = "Plus" }, .Quota = .{
        .reset_credits = 2,
        .reset_credits_known = true,
        .reset_cards = &cards,
        .buckets = &.{.{ .label = "Requests", .used_percent = 45 }},
    } }};
    h.s.data.quotas = &.{};
    h.s.show(.usage);
    a.setView(Harness.paint, &h);
    try a.frame();
    try click(a, m.id("usage.reset"));
    try t.expect(h.s.confirm_reset_open and h.last == null);
    // Select card-beta (index 2)
    try click(a, w.childId(m.id("usage.reset.card"), 2));
    try click(a, m.id("usage.reset.confirm"));
    const first_reset = h.last.?.reset_codex_quota_card;
    try t.expectEqualStrings("card-beta", first_reset.credit_id);
    try t.expect(first_reset.idempotency_key.len > 12);
    const saved_nonce = try t.allocator.dupe(u8, first_reset.idempotency_key);
    defer t.allocator.free(saved_nonce);
    // Reopening before clearing attempt reuses the exact same idempotency nonce
    try click(a, m.id("usage.reset"));
    try click(a, m.id("usage.reset.confirm"));
    try t.expectEqualStrings(saved_nonce, h.last.?.reset_codex_quota_card.idempotency_key);
    // Cancelling clears attempt so next attempt gets a fresh nonce
    try click(a, m.id("usage.reset"));
    try click(a, m.id("usage.reset.cancel"));
    try t.expect(!h.s.confirm_reset_open);
    try click(a, m.id("usage.reset"));
    try click(a, m.id("usage.reset.confirm"));
    try t.expect(!std.mem.eql(u8, saved_nonce, h.last.?.reset_codex_quota_card.idempotency_key));
}

test "4-source Project Picker has visible Clone Git Repo URL input plus Import and Create tabs" {
    const a = try Tester.init(t.allocator, 1024, 768, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    a.setView(Harness.paint, &h);
    try h.s.showProjectPicker();
    try a.frame();
    // Switch to Tab 3: Clone Repo
    try click(a, w.childId(m.id("picker.tabs"), 3));
    try t.expectEqual(@as(u8, 3), h.s.picker_tab);
    try a.frame();
    try click(a, m.id("picker.clone.url"));
    try a.textInput("https://github.com/Viking602/Kephal.git");
    try a.frame();
    try click(a, m.id("picker.clone.dir"));
    try a.keyDown(.a, .{ .ctrl = true });
    try a.textInput("/tmp/work");
    try a.frame();
    try click(a, m.id("picker.clone.submit"));
    try t.expectEqualStrings("https://github.com/Viking602/Kephal.git", h.last.?.project_clone_repo.url);
    try t.expectEqualStrings("/tmp/work", h.last.?.project_clone_repo.parent_dir);
    try t.expect(!h.s.picker.open);

    // Switch to Tab 2: Create New
    try h.s.showProjectPicker();
    try a.frame();
    try click(a, w.childId(m.id("picker.tabs"), 2));
    try a.frame();
    try click(a, m.id("picker.create.name"));
    try a.textInput("demo-app");
    try a.frame();
    try click(a, m.id("picker.create.submit"));
    try t.expectEqualStrings("demo-app", h.last.?.project_create_named.name);
    try t.expect(!h.s.picker.open);
}

test "large Zig preview wraps inside the card and recolors cached glyphs on a theme change" {
    const Preview = struct {
        fn paint(c: *w.UiContext, r: w.Rect) !void {
            const s: *m.SettingsState = @ptrCast(@alignCast(c.user_data.?));
            c.palette = s.appearancePalette(c.palette.dark);
            var f = m.Frame{ .s = s, .c = c };
            var scroll: m.Scroll = .{};
            var pane = try @import("controls.zig").Pane.begin(&f, r, r.w, m.id("preview.test"), &scroll);
            defer pane.restore();
            try @import("appearance_previews.zig").typographyPreview(&pane);
        }
    };
    const a = try Tester.init(t.allocator, 410, 1800, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.prefs.Language = "zh-Hans";
    h.s.prefs.ChatFontSize = 48;
    a.setView(Preview.paint, &h.s);
    for ([_]m.Str{ "light", "dark" }) |mode| {
        h.s.prefs.Appearance = mode;
        try a.frame();
        const last = try labelBounds(a, "}", .{ .px = 46.5, .mono = true }, null);
        try t.expect(last.y > 600 and last.bottom() < 1800);
        var strings: usize = 0;
        for (a.ctx.scene.items.items) |item| {
            if (item.classes != 16) continue;
            const q = item.i.rect;
            try t.expect(q[0] >= 0 and q[0] + q[2] <= 410);
            if (std.meta.eql(item.i.color, a.ctx.palette.ok_text)) strings += 1;
        }
        try t.expect(strings >= 13);
    }
}

test "message size accepts typed values, arrow steps, slider endpoints and independent reset" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.prefs.CodeFont = "Consolas";
    h.s.show(.appearance);
    a.setView(Harness.paint, &h);
    try a.frame();
    const page = try bounds(a, w.childId(m.id("settings.page"), 0));
    try a.wheel(page.x + 30, page.y + 80, 680);
    try a.frame();
    const key = m.id("chat.size.input");
    try click(a, key);
    try a.textInput("2");
    try a.frame();
    try t.expectEqual(14, h.s.prefs.chatFontSize());
    try a.textInput("1");
    try a.frame();
    try t.expectEqual(21, h.last.?.set_chat_font_size);
    try expectLabel(a, "At 8 am, the ferry Kephal sails through the mist toward a small island.", .{ .px = 21 });
    try a.keyDown(.up, .{});
    try a.frame();
    try t.expectEqual(22, h.last.?.set_chat_font_size);
    try a.textInput("99");
    try a.keyDown(.enter, .{});
    try a.frame();
    try t.expectEqual(22, h.s.prefs.chatFontSize());
    try t.expectEqualStrings("22", (try h.s.editor(key, "22", false)).text());
    try click(a, m.id("chat.size.minus"));
    try t.expectEqual(21, h.last.?.set_chat_font_size);
    try click(a, m.id("chat.size.plus"));
    try t.expectEqual(22, h.last.?.set_chat_font_size);
    const slider = try bounds(a, m.id("chat.size"));
    try a.click(slider.right() - 1, slider.y + 10);
    try a.frame();
    try t.expectEqual(48, h.last.?.set_chat_font_size);
    try a.keyDown(.home, .{});
    try a.frame();
    try t.expectEqual(8, h.last.?.set_chat_font_size);
    try click(a, m.id("chat.size.reset"));
    try t.expectEqual(14, h.last.?.set_chat_font_size);
    try t.expectEqualStrings("Consolas", h.s.prefs.CodeFont);
    try t.expectEqualStrings("14", (try h.s.editor(key, "14", false)).text());
}

test "Searchable Font Picker popover, live samples, Reset, Wallpaper Paste/Delete, and ReduceTransparency" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.data.ui_fonts = &.{ "", "Inter", "SF Pro" };
    h.s.data.code_fonts = &.{ "", "OpenSI Mono", "JetBrains Mono", "Consolas" };
    h.s.data.custom_wallpapers = &.{.{ .ref = "/tmp/my-bg.png", .name = "my-bg.png" }};
    h.s.show(.appearance);
    a.setView(Harness.paint, &h);
    try a.frame();
    h.s.data.reduce_transparency = true;
    try a.frame();
    try t.expectError(error.ControlNotVisible, bounds(a, m.id("reduce.transparency")));
    try t.expectEqual(@as(f32, 0), h.s.appearancePalette(false).glass_level);
    // Wallpaper Paste Clipboard Image
    try click(a, m.id("wallpaper.paste"));
    try t.expect(h.last.? == .wallpaper_paste_image);
    // The gallery and typography controls do not share a viewport on all hosts.
    const page = try bounds(a, w.childId(m.id("settings.page"), 0));
    try a.wheel(page.x + 30, page.y + 80, 320);
    try a.frame();
    // Delete custom wallpaper
    try click(a, w.childId(m.id("wallpaper.delete"), 0));
    try t.expectEqualStrings("/tmp/my-bg.png", h.last.?.wallpaper_delete);
    try a.wheel(page.x + 30, page.y + 80, 360);
    try a.frame();
    // Live sample previews rendered
    try expectLabel(a, "At 8 am, the ferry Kephal sails through the mist toward a small island.", .{ .px = 14 });
    try expectLabel(a, "System default", .{ .px = 12.5, .weight = .medium });
    try expectLabel(a, "Zig", .{ .px = 11.5, .weight = .semibold });
    const pal = h.s.appearancePalette(a.ctx.palette.dark);
    try expectZigLine(a, "pub fn status(hour: u8) []const u8 {", 12.5, &.{ .{ "pub fn", pal.accent2 }, .{ "u8", pal.info } });
    try expectZigLine(a, "    if (hour < 8) return \"Docked\";", 12.5, &.{ .{ "8", pal.wait_accent }, .{ "\"Docked\"", pal.ok_text } });
    // Open searchable Code Font picker popover, filter for "OpenSI", select it, then reset
    try click(a, m.id("code.font"));
    try t.expectEqual(@as(?u64, m.id("code.font")), h.s.font_picker_open);
    try a.textInput("OpenSI");
    try a.frame();
    try click(a, w.childId(w.childId(m.id("code.font"), 902), 1));
    try t.expectEqualStrings("OpenSI Mono", h.last.?.set_code_font);
    try t.expect(h.s.font_picker_open == null);
    try a.frame();
    // Explicit Reset-to-default button clears code font
    try click(a, w.childId(m.id("code.font"), 999));
    try t.expectEqualStrings("", h.last.?.set_code_font);

    try a.frame();
    try click(a, m.id("ui.font"));
    try a.textInput("sf pro");
    try a.frame();
    try click(a, w.childId(w.childId(m.id("ui.font"), 902), 2));
    try t.expectEqualStrings("SF Pro", h.last.?.set_ui_font);
    try t.expectEqualStrings("", h.s.prefs.CodeFont);
    try a.frame();
    try click(a, w.childId(m.id("ui.font"), 999));
    try t.expectEqualStrings("", h.last.?.set_ui_font);
}

test "Extensions opens Skills first, filters by agent and imports a matching host skill on tab four" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.prefs.Language = "zh";
    h.s.data.extensions = .{
        .mcps = &.{.{ .key = "docs", .config = .{ .name = "Docs", .command = "npx docs" } }},
        .host_skills = &.{.{ .key = "host-sk-1", .name = "Host Skill", .origin = "host-claude" }},
    };
    h.s.show(.extensions);
    a.setView(Harness.paint, &h);
    try a.frame();
    try t.expectEqual(@as(usize, 0), h.s.extension_tab);
    _ = try bounds(a, m.id("ext.skill.search"));
    for ([_]m.Str{ "技能 (0)", "MCP (1)", "插件 (0)", "钩子 (0)", "本机导入 (1)" }, 0..) |label, i| {
        _ = try labelBounds(a, label, .{ .px = 12, .weight = .medium }, try bounds(a, w.childId(m.id("ext.tabs"), i)));
    }
    _ = try bounds(a, m.id("ext.lens.all"));
    for ([_]m.Str{ "codex", "claude", "agy", "pi", "dim" }) |rid| _ = try bounds(a, m.keyed(m.id("ext.lens"), rid));
    try click(a, m.id("ext.clean_startup"));
    try t.expectEqual(false, h.last.?.extensions_save_settings.clean_startup.?);
    const host = w.childId(m.id("host.skill"), 0);
    try t.expectError(error.ControlNotVisible, bounds(a, host));
    try click(a, w.childId(m.id("ext.tabs"), 4));
    _ = try bounds(a, host);
    try click(a, m.keyed(m.id("ext.lens"), "codex"));
    try t.expectError(error.ControlNotVisible, bounds(a, host));
    try click(a, m.keyed(m.id("ext.lens"), "claude"));
    try click(a, host);
    try t.expectEqualStrings("host-sk-1", h.last.?.extension_import_host.key);
}

test "agent authentication, relay client, storage shutdown, project icon and terminal colors" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    a.setView(Harness.paint, &h);

    // Agents authentication
    h.s.data.auth_jobs = &.{.{
        .runtime = "codex",
        .action = "login",
        .state = "running",
        .auth_url = "https://auth.example.test/device",
        .user_code = "ABCD-9999",
    }};
    h.s.show(.agents);
    try a.frame();
    try click(a, m.keyed(m.id("runtime.auth.input"), "codex"));
    try a.textInput("callback-token-123");
    try a.frame();
    try click(a, m.keyed(m.id("runtime.auth.submit"), "codex"));
    try t.expectEqualStrings("callback-token-123", h.last.?.runtime_auth_input.text);
    try click(a, m.keyed(m.id("runtime.auth.cancel"), "codex"));
    try t.expectEqualStrings("codex", h.last.?.runtime_auth_cancel);

    // Relay host configuration, pairing and client connection
    h.s.data.relay = .{
        .config = .{ .enabled = true, .relay_url = "wss://relay.example.test", .host_name = "Studio" },
        .status = "Connected",
        .pairing = .{ .active = true, .pairing_code = "1234-5678", .qr_uri = "kephal-relay://pair/1234" },
        .client = .{ .saved_hosts = &.{.{ .id = "host-1", .host_name = "Remote Mac", .relay_url = "wss://relay.example.test" }} },
    };
    h.s.show(.relay);
    try a.frame();
    try click(a, m.id("relay.save"));
    try t.expectEqualStrings("wss://relay.example.test", h.last.?.relay_save_config.relay_url);
    try click(a, m.id("relay.pair.cancel"));
    try t.expect(h.last.? == .relay_pair_cancel);
    const relay_page = try bounds(a, w.childId(m.id("settings.page"), @backingInt(m.SettingsTab.relay)));
    try a.wheel(relay_page.x + 40, relay_page.y + 80, 600);
    try a.frame();
    try click(a, m.keyed(m.id("relay.host.connect"), "host-1"));
    try t.expectEqualStrings("host-1", h.last.?.relay_client_connect);

    // Data directory and shutdown confirmation
    h.s.data.connected = true;
    h.s.data.data_dir = "/Users/test/.kephal";
    h.s.prefs.Language = "zh";
    h.s.show(.data_storage);
    try a.frame();
    try a.advance(300);
    const reveal = try bounds(a, m.id("storage.reveal_dir"));
    const caption = try labelBounds(a, "在文件管理器中打开", .{ .px = 12, .weight = .medium }, reveal);
    try t.expect(caption.x >= reveal.x + 19 and caption.right() <= reveal.right());
    try click(a, m.id("storage.reveal_dir"));
    try t.expect(h.last.? == .reveal_data_dir);
    const storage_page = try bounds(a, w.childId(m.id("settings.page"), @backingInt(m.SettingsTab.data_storage)));
    try a.wheel(storage_page.x + 40, storage_page.y + 80, 1200);
    try a.frame();
    try click(a, m.id("daemon.shutdown"));
    try t.expect(h.s.confirm_shutdown and !h.s.open);

    try a.frame();
    try click(a, m.id("shutdown.confirm"));
    try t.expect(h.last.? == .shutdown_daemon_and_quit);

    // Project icon and removal confirmation
    h.s.show(.projects);
    try a.frame();
    const pkey = m.keyed(m.id("project"), "docs");
    const proj_page = try bounds(a, w.childId(m.id("settings.page"), @backingInt(m.SettingsTab.projects)));
    try a.advance(300);
    try a.frame();
    try click(a, w.childId(pkey, 22));
    try t.expect(h.s.project_icon_pop_open);
    try click(a, w.childId(m.id("proj.icon.col"), 1));
    try t.expectEqualStrings("blue", h.last.?.project_update.Icon.?.color);
    try a.keyDown(.escape, .{});
    try a.frame();
    try a.wheel(proj_page.x + 40, proj_page.y + 80, 900);
    try a.frame();
    try click(a, w.childId(pkey, 2));
    try t.expect(h.s.project_confirm_delete == pkey and h.last == null);
    try click(a, w.childId(pkey, 2));
    try t.expectEqualStrings("docs", h.last.?.project_remove);

    // Terminal color and opacity preferences
    var prefs = try m.protocol.parse(@import("app").prefs.Prefs, t.allocator, "{}");
    defer prefs.deinit();
    const term_intent = m.Terminal{
        .cursor_opacity = 75,
        .foreground = .{ 0x11, 0x22, 0x33 },
        .background = .{ 0x05, 0x06, 0x07 },
        .cursor_color = .{ 0xaa, 0xbb, 0xcc },
        .ansi_index = 2,
        .ansi_color = .{ 0x22, 0xc5, 0x5e },
    };
    try term_intent.apply(&prefs.value, prefs.arena.allocator());
    const obj = prefs.value.TerminalAppearance.?.object;
    try t.expectEqual(@as(i64, 75), obj.get("CursorOpacity").?.object.get("Value").?.integer);
    try t.expectEqual(@as(i64, 0x11), obj.get("Foreground").?.object.get("R").?.integer);
    try t.expectEqual(@as(i64, 0x22), obj.get("ANSI").?.array.items[2].object.get("R").?.integer);
}

test "both persisted Nebula spellings select the same preset and theme chip" {
    var h = Harness.init();
    defer h.s.deinit();
    for ([_]m.Str{ "nebula", "nebula-glass" }) |name| {
        h.s.prefs.Theme = name;
        try t.expectEqual(m.Theme.nebula, h.s.appearancePalette(false).preset);
    }
}

test "dirty agent footer stays pinned and reset restores the executable draft" {
    const a = try Tester.init(t.allocator, 1200, 790, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.agents);
    a.setView(Harness.paint, &h);
    try a.frame();
    try a.advance(320);
    const save = m.keyed(m.id("runtime.save"), "codex");
    try t.expectError(error.ControlNotVisible, bounds(a, save));
    const exe = try h.s.editor(m.keyed(m.id("runtime.exe"), "codex"), "", false);
    try exe.setText("my-codex");
    try a.frame();
    const at_top = try bounds(a, save);
    try t.expectEqual(@as(f32, 28), at_top.h);
    const r = try bounds(a, w.childId(m.id("settings.page"), @backingInt(m.SettingsTab.agents)));
    try a.wheel(r.x + 36, r.y + 90, 550);
    try a.frame();
    try t.expectEqual(at_top.y, (try bounds(a, save)).y);
    try click(a, save);
    try t.expectEqualStrings("my-codex", h.last.?.runtime_save_config.config.executable);
    try click(a, m.keyed(m.id("runtime.reset"), "codex"));
    try t.expectEqualStrings("", exe.text());
    try a.frame();
    try t.expectError(error.ControlNotVisible, bounds(a, save));
}

test "project overrides emit per-project settings and script controls route the active worktree" {
    const Local = struct {
        state: m.SettingsState,
        scroll: m.Scroll = .{},
        invocations: usize = 0,
        override_disabled: bool = false,
        plugin_page: bool = false,
        fn invoke(ctx: ?*anyopaque, call: m.PluginInvocation) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            try t.expectEqualStrings("notes", call.plugin_id);
            try t.expectEqualStrings("/repo", call.project_path);
            try t.expectEqualStrings("/repo/topic", call.worktree);
            if (self.invocations == 0) try t.expectEqualStrings("summary", call.command) else try t.expectEqualStrings("lookup", call.tool);
            self.invocations += 1;
        }
        fn paint(c: *w.UiContext, r: w.Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            var frame = m.Frame{ .s = &self.state, .c = c };
            var pane = try @import("controls.zig").Pane.begin(&frame, r, r.w, m.id("test.project.plugins"), &self.scroll);
            defer pane.restore();
            if (self.plugin_page) try @import("extensions_tab.zig").paint(&pane) else try @import("extensions_tab.zig").projectOverrides(&pane, self.state.data.projects[0]);
            try pane.finish();
            for (frame.actions.items) |action| if (action == .extensions_save_settings) {
                const projects_map = action.extensions_save_settings.project_overrides.?;
                const ov = projects_map.map.values()[0];
                self.override_disabled = ov.skills.?.map.get("managed:lint") == false;
            };
        }
    };
    const a = try Tester.init(t.allocator, 1100, 880, false);
    defer a.deinit();
    var v = Local{ .state = m.SettingsState.init(t.allocator) };
    defer v.state.deinit();
    v.state.data = .{ .projects = &.{.{ .ID = "repo", .Path = "/repo" }}, .threads = &.{.{ .ID = "topic", .Worktree = "/repo/topic" }}, .active_project = "repo", .active_thread = "topic", .plugin_invoker = .{ .context = &v, .invoke = Local.invoke }, .extensions = .{ .skills = &.{.{ .key = "managed:lint", .name = "Lint" }}, .plugins = &.{.{ .key = "script:notes", .id = "notes", .name = "Notes", .enabled = true, .script = .{ .entry = "main.ts" }, .script_commands = &.{.{ .name = "summary" }}, .script_tools = &.{.{ .name = "lookup" }} }} } };
    a.setView(Local.paint, &v);
    try a.frame();
    const scope = m.keyed(m.id("project.extensions"), "repo");
    try click(a, w.childId(scope, 1));
    try a.frame();
    try click(a, w.childId(m.keyed(w.childId(scope, 10), "managed:lint"), 2));
    try t.expect(v.override_disabled);
    v.plugin_page = true;
    v.state.extension_tab = 2;
    try a.frame();
    const key = m.keyed(m.id("plugin.item"), "script:notes");
    const cmd = m.keyed(w.childId(key, 20), "summary");
    try t.expectEqual(@as(f32, 23), (try bounds(a, cmd)).h);
    try click(a, cmd);
    try click(a, m.keyed(w.childId(key, 21), "lookup"));
    try t.expectEqual(@as(usize, 2), v.invocations);
}

test "switch track and thumb keep their dimensions inside a larger hit target and segmented items are 26 high" {
    const Fixture = struct {
        checked: bool = false,
        fn paint(c: *w.UiContext, _: w.Rect) !void {
            const self: *@This() = @ptrCast(@alignCast(c.user_data.?));
            const sw = try w.switchToggle(c, 913, rect(10, 10, 60, 40), self.checked);
            if (sw.changed) self.checked = sw.checked;
            _ = try w.segmentedControl(c, 914, rect(10, 60, 220, 42), &.{ "Short", "Longer option" }, 0);
        }
        fn painted(a: *Tester, target: w.Rect) bool {
            for (a.ctx.scene.items.items) |item| if (std.meta.eql(item.i.rect, a.ctx.pixels(target))) return true;
            return false;
        }
    };
    const a = try Tester.init(t.allocator, 300, 160, false);
    defer a.deinit();
    var f = Fixture{};
    a.setView(Fixture.paint, &f);
    try a.frame();
    try t.expect(Fixture.painted(a, rect(24, 21, 32, 18)));
    try t.expect(Fixture.painted(a, rect(27, 24, 12, 12)));
    const first = try bounds(a, w.childId(914, 0));
    const second = try bounds(a, w.childId(914, 1));
    try t.expectEqual(@as(f32, 26), first.h);
    try t.expectEqual(@as(f32, 12.5), first.x);
    try t.expect(second.w > first.w);
    try click(a, 913);
    try t.expect(f.checked);
    for (0..50) |_| try a.advance(16);
    try t.expect(Fixture.painted(a, rect(41, 24, 12, 12)));
}

test "OpenCode and Pi OAuth actions target their own provider and runtime" {
    const a = try Tester.init(t.allocator, 1400, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.agents);
    h.s.runtime_index = 5;
    h.s.data.runtimes = &.{
        .{ .ID = "opencode", .Available = true, .Account = .{ .oauth_providers = &.{
            .{ .id = "openai", .connected = true, .credential_id = "cred_test" },
            .{ .id = "github-copilot" },
            .{ .id = "xai" },
        } } },
        .{ .ID = "pi", .Available = true },
    };
    a.setView(Harness.paint, &h);
    try a.frame();
    try click(a, m.keyed(m.id("opencode.oauth.login"), "github-copilot"));
    try t.expectEqualStrings("opencode", h.last.?.runtime_oauth_login.runtime);
    try t.expectEqualStrings("github-copilot", h.last.?.runtime_oauth_login.provider);
    try click(a, m.keyed(m.id("opencode.oauth.logout"), "cred_test"));
    try t.expectEqualStrings("opencode", h.last.?.runtime_oauth_logout.runtime);
    try t.expectEqualStrings("openai", h.last.?.runtime_oauth_logout.provider);
    try t.expectEqualStrings("cred_test", h.last.?.runtime_oauth_logout.credential_id);
    try click(a, w.childId(m.id("agents"), 4));
    try a.advance(260);
    try click(a, m.keyed(m.id("pi.oauth.login"), "github-copilot"));
    try t.expectEqualStrings("pi", h.last.?.runtime_oauth_login.runtime);
}

test "Pi update sends a single upgrade, offers cancellation while running and retry after failure" {
    const a = try Tester.init(t.allocator, 1400, 900, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.agents);
    h.s.runtime_index = 4;
    h.s.data.runtimes = &.{.{ .ID = "pi", .Available = true, .Path = "C:\\Pi folder\\pi.cmd", .Version = "1.8.0", .LatestVersion = "1.10.0", .UpdateAvailable = true }};
    a.setView(Harness.paint, &h);
    try a.frame();
    const upgrade = m.keyed(m.id("runtime.upgrade"), "pi");
    try click(a, upgrade);
    try t.expectEqual(@as(usize, 1), h.count);
    try t.expect(h.last.?.runtime_install_method.upgrade);
    try t.expectEqualStrings("pi", h.last.?.runtime_install_method.runtime);
    var jobs: m.protocol.Map(m.protocol.InstallJob) = .{};
    defer jobs.map.deinit(t.allocator);
    try jobs.map.put(t.allocator, "pi", .{ .runtime = "pi", .action = "update", .state = "running" });
    h.s.data.install_status = .{ .jobs = jobs };
    try a.frame();
    try t.expectError(error.ControlNotVisible, bounds(a, upgrade));
    try click(a, m.keyed(m.id("runtime.install.cancel"), "pi"));
    try t.expectEqualStrings("pi", h.last.?.runtime_install_cancel);
    jobs.map.getPtr("pi").?.state = "failed";
    try a.frame();
    try click(a, m.keyed(m.id("runtime.install.method"), "pi"));
    try t.expect(h.last.?.runtime_install_method.upgrade);
    try t.expectEqualStrings("pi", h.last.?.runtime_install_method.runtime);
}

test "Agents hero only shows Up to date when LatestVersion is known and not outdated" {
    const a = try Tester.init(t.allocator, 1400, 900, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.agents);
    h.s.runtime_index = 0; // codex
    a.setView(Harness.paint, &h);

    // 1. Version known, LatestVersion missing => must NOT claim "Up to date".
    h.s.data.runtimes = &.{.{
        .ID = "codex",
        .Available = true,
        .Path = "C:\\codex.exe",
        .Version = "codex-cli 0.174.0",
        .LatestVersion = "",
        .UpdateAvailable = false,
    }};
    try a.frame();
    try t.expectError(error.MissingLabel, expectLabel(a, "Up to date", .{ .px = 11.5 }));

    // 2. Outdated => shows upgrade action button and does NOT show "Up to date".
    h.s.data.runtimes = &.{.{
        .ID = "codex",
        .Available = true,
        .Path = "C:\\codex.exe",
        .Version = "codex-cli 0.174.0",
        .LatestVersion = "0.175.0",
        .UpdateAvailable = true,
    }};
    try a.frame();
    _ = try bounds(a, m.keyed(m.id("runtime.upgrade"), "codex"));
    try t.expectError(error.MissingLabel, expectLabel(a, "Up to date", .{ .px = 11.5 }));

    // 3. Verified latest => shows "Up to date".
    h.s.data.runtimes = &.{.{
        .ID = "codex",
        .Available = true,
        .Path = "C:\\codex.exe",
        .Version = "codex-cli 0.175.0",
        .LatestVersion = "0.175.0",
        .UpdateAvailable = false,
    }};
    try a.frame();
    try expectLabel(a, "Up to date", .{ .px = 11.5 });
}

test "Sandbox rail hides none badge and page renders badges, sections and test panel" {
    const a = try Tester.init(t.allocator, 1440, 900, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.sandbox);
    h.s.data.settings.sandbox.backend = "none";
    h.s.data.sandbox_backends = &.{
        .{ .id = "none", .name = "None (host)", .kind = "none", .available = true, .implemented = true },
        .{ .id = "wsl", .name = "WSL", .kind = "vm", .available = true, .implemented = false, .path = "C:\\WINDOWS\\system32\\wsl.exe", .reason = "Detected; not supported yet" },
        .{ .id = "docker", .name = "Docker", .kind = "container", .available = false, .implemented = false, .reason = "Not installed" },
        .{ .id = "bwrap", .name = "bubblewrap (bwrap)", .kind = "namespace", .available = true, .implemented = true, .path = "/usr/bin/bwrap" },
    };
    h.s.data.sandbox_policy_preview = "No sandbox: processes run on the host with your full user rights.";
    h.s.data.sandbox_test_result = .{ .backend = "none", .ok = true, .output = "No sandbox selected: commands run on the host." };
    a.setView(Harness.paint, &h);
    try a.frame();

    // Sidebar rail must hide "none" when host mode is selected
    try t.expectError(error.MissingLabel, expectLabel(a, "none", .{ .px = 11, .mono = true, .weight = .medium }));

    // Backend badges and WSL path meta
    try expectLabel(a, "Default", .{ .px = 10, .weight = w.numericWeight(580) });
    try expectLabel(a, "Not supported yet", .{ .px = 10, .weight = w.numericWeight(580) });
    try expectLabel(a, "Not found", .{ .px = 10, .weight = w.numericWeight(580) });
    try expectLabel(a, "Detected", .{ .px = 10, .weight = w.numericWeight(580) });
    try expectLabel(a, "C:\\WINDOWS\\system32\\wsl.exe", .{ .px = 10.5, .mono = true });
    try expectLabel(a, "Policy", .{ .px = 12, .weight = .medium });

    // Scroll to Effective policy & test result card
    h.s.pages[@backingInt(m.SettingsTab.sandbox)].offset = 650;
    try a.frame();
    try expectLabel(a, "Effective policy", .{ .px = 12, .weight = .medium });
    try expectLabel(a, "Sandbox works", .{ .px = 13, .weight = w.numericWeight(620) });

    // Non-none backend shows friendly label in sidebar rail
    h.s.data.settings.sandbox.backend = "bwrap";
    h.s.pages[@backingInt(m.SettingsTab.sandbox)].offset = 0;
    try a.frame();
    try expectLabel(a, "Bubblewrap", .{ .px = 11, .mono = true, .weight = .medium });
}

test "interactive OAuth flow card clears on completion and hides stale URL on failure" {
    const a = try Tester.init(t.allocator, 1600, 1000, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    a.setView(Harness.paint, &h);
    h.s.show(.agents);

    // 1. Running OAuth job renders Open/Copy URL buttons and callback input
    h.s.data.auth_jobs = &.{.{
        .runtime = "codex",
        .action = "login",
        .state = "running",
        .auth_url = "https://auth.example.test/oauth",
        .user_code = "ABCD-9999",
    }};
    try a.frame();
    _ = try bounds(a, m.keyed(m.id("runtime.auth.open"), "codex"));
    _ = try bounds(a, m.keyed(m.id("runtime.auth.cancel"), "codex"));

    // 2. Completed ("succeeded") OAuth job clears the entire flow card (even if stale URL/message present)
    h.s.data.auth_jobs = &.{.{
        .runtime = "codex",
        .action = "login",
        .state = "succeeded",
        .message = "Connected",
        .auth_url = "https://auth.example.test/oauth",
        .user_code = "ABCD-9999",
    }};
    try a.frame();
    try t.expectError(error.ControlNotVisible, bounds(a, m.keyed(m.id("runtime.auth.open"), "codex")));
    try t.expectError(error.ControlNotVisible, bounds(a, m.keyed(m.id("runtime.auth.cancel"), "codex")));

    // 3. Failed OAuth job shows Dismiss button without leaking stale authorization URL or device code
    h.s.data.auth_jobs = &.{.{
        .runtime = "codex",
        .action = "login",
        .state = "failed",
        .message = "Authentication failed.",
        .auth_url = "https://auth.example.test/oauth",
        .user_code = "ABCD-9999",
    }};
    try a.frame();
    try t.expectError(error.ControlNotVisible, bounds(a, m.keyed(m.id("runtime.auth.open"), "codex")));
    try click(a, m.keyed(m.id("runtime.auth.cancel"), "codex"));
    try t.expectEqualStrings("codex", h.last.?.runtime_auth_cancel);
}

// Go: TestCodexToolImageCompatSettingsControl.
test "Codex image tool output setting shows for a Codex Responses provider and saves the chosen mode" {
    const a = try Tester.init(t.allocator, 1400, 900, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.model_providers);
    h.s.data.runtimes = &.{};
    h.s.data.settings.model_providers = &.{
        .{ .id = "opencode-go", .name = "OpenCode Go", .api = "multi", .base_url = "https://opencode.ai/inference/go", .api_key = "oc_sk_test", .enabled = true, .agents = &.{ "codex", "pi" } },
        .{ .id = "anthro", .name = "Anthro", .api = "anthropic-messages", .base_url = "https://example.test", .enabled = true },
    };
    a.setView(Harness.paint, &h);
    const pid = studio.providerId("opencode-go", false);
    h.s.provider = pid;
    h.s.provider_config_open = true;
    try a.frame();
    try a.frame();

    const seg = w.childId(pid, 44);
    _ = try bounds(a, w.childId(seg, 0));
    try click(a, w.childId(seg, 1));
    try a.frame();
    try click(a, w.childId(pid, 5));
    try t.expectEqualStrings("user_message", h.last.?.provider_save.codex_tool_image_compat);

    try click(a, w.childId(seg, 2));
    try a.frame();
    try click(a, w.childId(pid, 5));
    try t.expectEqualStrings("native", h.last.?.provider_save.codex_tool_image_compat);

    // The mode is per provider and only for Codex over the Responses wire.
    const other = studio.providerId("anthro", false);
    h.s.provider = other;
    try a.frame();
    try a.frame();
    try t.expectError(error.ControlNotVisible, bounds(a, w.childId(w.childId(other, 44), 0)));
}

test "Codex image tool output mode normalizes stored spellings" {
    const M = @import("model_studio.zig").ImageCompat;
    try t.expectEqual(M.user_message, M.fromConfig(" Lift "));
    try t.expectEqual(M.native, M.fromConfig("passthrough"));
    try t.expectEqual(M.auto, M.fromConfig("bogus"));
    try t.expectEqualStrings("", M.auto.wire());
    const show = @import("model_studio.zig").showsCodexToolImageCompat;
    try t.expect(show(.{ .api = "openai-responses", .enabled = true }));
    try t.expect(!show(.{ .api = "openai-completions", .enabled = true }));
    try t.expect(!show(.{ .api = "multi", .enabled = true, .agents = &.{"pi"} }));
    try t.expect(!show(.{ .api = "openai-responses", .enabled = false }));
}

fn fetchedModels(comptime n: usize) [n]m.protocol.CustomModelEntry {
    var out: [n]m.protocol.CustomModelEntry = undefined;
    inline for (0..n) |i| out[i] = .{ .id = std.fmt.comptimePrint("model-{d:0>2}", .{i + 1}), .name = std.fmt.comptimePrint("Model {d:0>2}", .{i + 1}), .enabled = true };
    return out;
}

// Go: TestModelProvidersNoNestedScrollbars (0fae05a).
test "provider wizard step 3 pins Back and Save on desktop and the fetched drawer expands inline" {
    const a = try Tester.init(t.allocator, 1360, 860, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.model_providers);
    h.s.data.runtimes = &.{};
    h.s.data.settings.model_providers = &.{.{ .id = "custom-1", .name = "Local" }};
    const fetched = fetchedModels(25);
    h.s.data.fetched_models = &fetched;
    a.setView(Harness.paint, &h);
    try a.frame();
    try click(a, m.id("provider.add"));
    const pid = studio.providerId("custom-2", false);
    try click(a, w.childId(pid, 33));
    try click(a, w.childId(pid, 33));
    try a.frame();

    // The drawer shows 8 fetched models, then a toggle expands all 25 in place.
    try click(a, w.childId(pid, 63));
    try a.frame();
    _ = try bounds(a, w.childId(w.childId(pid, 76), 7));
    try t.expectError(error.ControlNotVisible, bounds(a, w.childId(w.childId(pid, 76), 8)));
    try click(a, w.childId(pid, 77));
    try a.frame();
    _ = try bounds(a, w.childId(w.childId(pid, 76), 8));
    try t.expect(h.s.provider_fetch_show_all);

    // Save stays at the same place inside the window while the step scrolls.
    const save_before = try bounds(a, w.childId(pid, 5));
    try t.expect(save_before.bottom() <= 860);
    const first_before = try bounds(a, w.childId(w.childId(pid, 76), 0));
    try a.wheel(save_before.x + 40, save_before.y - 200, 400);
    try a.frame();
    try a.advance(400);
    try a.frame();
    const save_after = try bounds(a, w.childId(pid, 5));
    try t.expectEqual(save_before.y, save_after.y);
    const first_after = bounds(a, w.childId(w.childId(pid, 76), 0)) catch w.rect(0, -1000, 0, 0);
    try t.expect(first_after.y < first_before.y);
}

test "provider wizard step 3 keeps Back and Save inline on a short pane" {
    const a = try Tester.init(t.allocator, 1360, 400, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.model_providers);
    h.s.data.runtimes = &.{};
    h.s.data.settings.model_providers = &.{.{ .id = "custom-1", .name = "Local" }};
    const fetched = fetchedModels(25);
    h.s.data.fetched_models = &fetched;
    a.setView(Harness.paint, &h);
    try a.frame();
    try click(a, m.id("provider.add"));
    const pid = studio.providerId("custom-2", false);
    h.s.provider_wizard_step = 2;
    h.s.provider_fetch_drawer_open = true;
    h.s.provider_fetch_show_all = true;
    try a.frame();
    try a.frame();
    // All 25 rows push Save below the fold: on a short pane it is not pinned.
    try t.expectError(error.ControlNotVisible, bounds(a, w.childId(pid, 5)));
}

test "Appearance streaming text tuning controls update prefs, run live GPU preview, and honor reduced motion" {
    const a = try Tester.init(t.allocator, 1600, 1000, true);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.appearance);
    a.setView(Harness.paint, &h);
    try a.frame();

    const page = try bounds(a, w.childId(m.id("settings.page"), 0));
    try a.wheel(page.x + 30, page.y + 80, 1180);
    try a.frame();

    // Select Pixel trail chip (index 3) and verify set_stream_config intent + prefs update.
    try click(a, w.childId(m.id("stream.effect"), 3));
    try t.expectEqualStrings("pixel-trail", h.s.prefs.streamText().effect);
    try t.expectEqualStrings("pixel-trail", h.last.?.set_stream_config.effect);

    // Select Phrase unit (index 3).
    try click(a, w.childId(m.id("stream.unit"), 3));
    try t.expectEqualStrings("phrase", h.s.prefs.streamText().unit);

    // Toggle smart matching off.
    try click(a, m.id("stream.smart"));
    try t.expect(!h.s.prefs.streamText().smart_context);

    // Advance into the live preview wait + stream phases and verify pixels animate on Vulkan.
    try a.wheel(page.x + 30, page.y + 80, 280);
    try a.frame();
    const wait_frame = try a.readbackBGRA(t.allocator);
    defer t.allocator.free(wait_frame);
    try a.advance(1100);
    const stream_frame = try a.readbackBGRA(t.allocator);
    defer t.allocator.free(stream_frame);
    try t.expect(!std.mem.eql(u8, wait_frame, stream_frame));

    // Reset restores defaults cleanly.
    try click(a, m.id("stream.reset_all"));
    try t.expect(h.s.prefs.streamText().isDefault());

    // After finishing its one-shot preview, it parks cleanly at 0.0 FPS.
    for (0..220) |_| try a.advance(16);
    try expectIdle(a);

    // Reduced motion parks the live preview immediately at 0 FPS even right after Replay.
    a.ctx.scheduler.reduce_motion = true;
    try click(a, m.id("stream.preview.replay"));
    try a.advance(50);
    try expectIdle(a);
}

test "Issue #27: Usage tab displays live loading state, updated confirmation, and readable error banner on quota refresh" {
    const a = try Tester.init(t.allocator, 1400, 900, false);
    defer a.deinit();
    var h = Harness.init();
    defer h.s.deinit();
    h.s.show(.usage);
    a.setView(Harness.paint, &h);

    // 1. Loading state shows "Refreshing..." button label, in-progress banner, and animates spinner.
    h.s.data.quotas_loading = true;
    try a.frame();
    try expectLabel(a, "Refreshing…", .{ .px = 12, .weight = w.numericWeight(540) });
    try expectLabel(a, "Refreshing quota from connected providers…", .{ .px = 12 });
    try t.expect(a.frameRequested());

    // 2. Error state clears spinner, shows readable failure banner, and settles to 0 FPS.
    h.s.data.quotas_loading = false;
    h.s.data.quotas_refresh_error = "HTTP 404 from /v1/usage";
    try a.frame();
    try expectLabel(a, "Refresh quota", .{ .px = 12, .weight = w.numericWeight(540) });
    try expectLabel(a, "Quota refresh failed: HTTP 404 from /v1/usage", .{ .px = 12 });
    for (0..40) |_| try a.advance(16);
    try expectIdle(a);

    // 3. Success state shows confirmation banner even when quota numbers did not change.
    h.s.data.quotas_refresh_error = "";
    h.s.data.quotas_refresh_ok = true;
    try a.frame();
    try expectLabel(a, "Quota refreshed.", .{ .px = 12 });
    for (0..40) |_| try a.advance(16);
    try expectIdle(a);
}
