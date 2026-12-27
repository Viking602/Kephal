//! On-demand runtime process & resource monitor popover (CPU, Memory, GPU).
//! Zero background polling and zero persistence: samples live OS process tree
//! metrics only while the popover is open, and releases all state on close.
const std = @import("std");
const b = @import("mod.zig");
const w = b.w;
const rect = b.rect;
const pm = b.ui.platform.process_metrics;
const A = std.mem.Allocator;
const Color = b.ui.theme.Color;

const popover_id = b.id("runtime.monitor.pop");
const button_id = b.id("runtime.monitor");

pub const State = struct {
    open: bool = false,
    anchor: b.R = .{},
    list: ?b.core.virtual_list.VirtualList = null,
    hovered_proc: ?usize = null,
    hovered_anchor: b.R = .{},
    col_scroll_pad: f32 = 0,
    sampler: pm.Sampler = .{},
    snapshot: ?pm.Snapshot = null,
    last_sample_at: f64 = -100,
    refresh_requested: bool = false,
    /// When true in unit tests, keeps the supplied `snapshot` instead of sampling host OS.
    freeze_snapshot: bool = false,

    pub fn deinit(self: *State, a: A) void {
        self.clear(a);
        self.sampler.deinit(a);
    }

    pub fn clear(self: *State, a: A) void {
        if (self.snapshot) |*snap| {
            snap.deinit(a);
            self.snapshot = null;
        }
        if (self.list) |*l| {
            l.deinit();
            self.list = null;
        }
        self.sampler.reset();
        self.last_sample_at = -100;
        self.refresh_requested = false;
        self.hovered_proc = null;
        self.hovered_anchor = .{};
    }

    fn ensureList(self: *State, a: A) *b.core.virtual_list.VirtualList {
        if (self.list == null) {
            var l = b.core.virtual_list.VirtualList.init(a);
            l.setEstimatedHeight(proc_row_h);
            l.preserve_anchor = false;
            self.list = l;
        }
        return &self.list.?;
    }

    pub fn close(self: *State, a: A) void {
        self.open = false;
        if (!self.freeze_snapshot) self.clear(a);
    }

    fn nextSampleAt(self: *const State) f64 {
        // Get a second CPU/GPU counter reading soon after opening.
        const interval: f64 = if (self.snapshot != null and !self.snapshot.?.has_rate_delta) 0.25 else 1.2;
        return self.last_sample_at + interval;
    }
};

pub fn formatBytes(a: A, bytes: u64) ![]const u8 {
    if (bytes == 0) return "0 B";
    const f: f64 = @floatFromInt(bytes);
    const gib: f64 = 1024.0 * 1024.0 * 1024.0;
    const mib: f64 = 1024.0 * 1024.0;
    const kib: f64 = 1024.0;
    if (f >= gib) return std.fmt.allocPrint(a, "{d:.2} GiB", .{f / gib});
    if (f >= 100.0 * mib) return std.fmt.allocPrint(a, "{d:.0} MiB", .{f / mib});
    if (f >= mib) return std.fmt.allocPrint(a, "{d:.1} MiB", .{f / mib});
    if (f >= kib) return std.fmt.allocPrint(a, "{d:.0} KiB", .{f / kib});
    return std.fmt.allocPrint(a, "{d} B", .{bytes});
}

fn formatPercent(a: A, pct: f32) ![]const u8 {
    if (pct >= 100.0) return std.fmt.allocPrint(a, "{d:.0}%", .{pct});
    return std.fmt.allocPrint(a, "{d:.1}%", .{pct});
}

fn refreshNow(f: *b.Frame) void {
    const mon = &f.s.monitor;
    if (mon.freeze_snapshot) return;
    mon.refresh_requested = false;
    mon.last_sample_at = f.c.now;
    const next = mon.sampler.sample(f.s.allocator, f.store.daemon_pid) catch return;
    if (mon.snapshot) |*old| old.deinit(f.s.allocator);
    mon.snapshot = next;
}

fn roleColor(p: b.ui.theme.Palette, role: pm.Role) Color {
    return switch (role) {
        .gui => p.accent,
        .daemon => p.ok_text,
        .browser => p.accent2,
        .agent, .usage => p.info,
        .mcp => p.wait_accent,
        .shell => p.success,
        .launcher, .child => p.text_subtle,
    };
}

fn roleLabel(f: *b.Frame, proc: pm.ProcessInfo) []const u8 {
    if (f.s.language != .zh_CN) return proc.label;
    return switch (proc.role) {
        .gui => "Kephal 界面",
        .daemon => "Kephal 守护进程",
        .launcher => "Kephal 启动器",
        .usage => "AGY 额度查询",
        .shell => "终端 Shell",
        else => proc.label,
    };
}

/// Compact 26x26 titlebar icon button opening the on-demand Runtime Monitor popover.
pub fn headerButton(f: *b.Frame, edge: *f32, min_x: f32, bar_y: f32) !void {
    if (edge.* - 28 - 6 < min_x) {
        f.s.monitor.anchor = .{};
        return;
    }
    const c = f.c;
    const s = f.s;
    const p = c.palette;
    const r = s.chrome.hit(rect(edge.* - 28, bar_y + 6, 28, 28));
    s.monitor.anchor = r;

    const v = try c.control(button_id, r, true);
    const first = c.scene.items.items.len;
    const active = s.monitor.open;
    {
        const press = try w.ButtonPress.begin(c, button_id, v);
        defer press.apply(c, r);
        press.trackPointer(c, r);
        try b.ui.glass.paintHoverLiquidButton(
            c,
            r,
            w.ControlMetrics.radius(r.h),
            if (active) .accent_subtle else .subtle,
            v.hovered,
            v.pressed,
            v.focused,
            false,
            active,
            press.hover,
            press.lean(c, r),
            std.math.clamp(press.amount, 0, 1),
            press.light,
        );
        const fg = if (active) p.accent else if (v.hovered or v.pressed) p.text else p.text_muted;
        try c.icon(.cpu, rect(r.x + (r.w - 14.5) / 2, r.y + (r.h - 14.5) / 2, 14.5, 14.5), fg);
    }

    if (b.ui.gpu.tracks_drawables) c.scene.markTitleControl(first);
    if (v.hovered and !active and !v.focused) {
        const elapsed = c.now - c.hover_since;
        if (elapsed >= 0.4) {
            try w.tooltip(c, r, s.tr("Runtime monitor & processes", "运行指标与进程监控"));
        } else {
            c.scheduleWake(0.4 - elapsed);
        }
    }
    if (v.clicked) {
        const next_open = !s.monitor.open;
        b.composer.closeAllMenus(&s.compose);
        s.stats_pop_open = false;
        s.quota_open = false;
        s.chrome.branch_open = false;
        s.monitor.open = next_open;
        // Keep the final rows and panel height through the closing animation.
        // popover() releases the sample when the transition unmounts.
        c.requestFrame();
    }
    edge.* = r.x - 6;
}

fn metricTile(c: *b.C, r: b.R, label: []const u8, value: []const u8, ink: Color) !void {
    const p = c.palette;
    const t = b.ui.theme;
    const white = t.hex(0xffffff);
    const base = if (p.dark)
        (if (p.surface[3] >= 200.0 / 255.0) p.surface else t.mix(t.withAlpha(p.panel_opaque, 1), white, 0.06))
    else if (p.surface_raised[3] >= 200.0 / 255.0)
        p.surface_raised
    else
        white;
    const solid = p.glass_level <= 0.005;
    const border = if (solid) p.border else if (p.dark) t.mix(p.border, t.withAlpha(white, 0.24), 0.34) else t.mix(p.border, t.withAlpha(white, 0.78), 0.38);
    if (!solid and !p.dark) {
        var q = c.pixels(r);
        q[1] += c.scale;
        try c.scene.shadow(q, 11 * c.scale, t.withAlpha(p.shadow, 0.14), 3 * c.scale, c.pixels(r), false);
    }
    try c.border(r, 11, t.withAlpha(base, t.glassTint(if (p.dark) 0.34 else 0.56, p.glass_level)), border, 1);
    var line = try c.text.layoutLines(c.temp(), value, .{ .px = 14.5 * c.scale, .weight = b.weight(660), .tnum = true }, @max(0, r.w - 14) * c.scale, .none, true);
    defer line.deinit();
    try line.emitGlyphs(c.scene, (r.x + r.w / 2) * c.scale - line.metrics.width / 2, (r.y + 9) * c.scale, ink);
    const label_y = r.y + 9 + line.line_height / c.scale + 2.5;
    try c.labelStyled(rect(r.x + 6, label_y, r.w - 12, 13), label, .{ .px = 10.5, .weight = b.weight(500), .color = p.text_subtle, .align_x = .center });
}

const panel_w: f32 = 444;
const panel_h: f32 = 408;
const gpu_col_w: f32 = 54;
const mem_col_w: f32 = 74;
const cpu_col_w: f32 = 54;
const proc_row_h: f32 = 40;

const Columns = struct {
    cpu: f32,
    memory: f32,
    gpu: f32,

    fn fromRight(right: f32) Columns {
        const gpu = right - gpu_col_w;
        const memory = gpu - mem_col_w - 6;
        return .{ .cpu = memory - cpu_col_w - 6, .memory = memory, .gpu = gpu };
    }
};

fn memoryLabel(s: *const b.WorkbenchState, metric: pm.MemoryMetric, compact: bool) []const u8 {
    return switch (metric) {
        .platform_default => if (compact) s.tr("MEM", "内存") else s.tr("Memory", "内存占用"),
        .private_working_set => s.tr(if (compact) "Private WS" else "Private working set", "私有工作集"),
        .working_set => s.tr("Working set", "工作集"),
        .pss => if (compact) "PSS" else s.tr("Proportional set size", "分摊内存 (PSS)"),
        .physical_footprint => s.tr(if (compact) "Footprint" else "Physical footprint", "内存足迹"),
        .rss => if (compact) "RSS" else s.tr("Resident size (RSS)", "常驻内存 (RSS)"),
    };
}

fn memoryValue(a: A, bytes: ?u64) ![]const u8 {
    return if (bytes) |value| try formatBytes(a, value) else "—";
}

fn processTip(a: A, s: *const b.WorkbenchState, metric: pm.MemoryMetric, proc: pm.ProcessInfo) ![]const u8 {
    // A long command line may be clipped at the edge of the window.
    const label: ?[]const u8 = switch (metric) {
        .private_working_set => s.tr("Working set incl. shared pages", "含共享页的工作集"),
        .pss, .physical_footprint => memoryLabel(s, .rss, false),
        else => null,
    };
    if (label) |name| if (proc.resident_bytes) |resident| {
        return std.fmt.allocPrint(a, "PID {d} (PPID {d}) · {s} {s} · {s}", .{ proc.pid, proc.ppid, name, try formatBytes(a, resident), proc.cmdline });
    };
    return std.fmt.allocPrint(a, "PID {d} (PPID {d}) · {s}", .{ proc.pid, proc.ppid, proc.cmdline });
}

fn gpuValue(a: A, snap: pm.Snapshot) ![]const u8 {
    if (snap.has_proc_gpu) return if (snap.has_rate_delta) try formatPercent(a, snap.total_gpu_percent) else "…";
    return if (snap.device_gpu_percent) |dp| try formatPercent(a, dp) else "—";
}

fn hasDeviceLine(snap: pm.Snapshot) bool {
    return snap.device_gpu_name.len > 0 or snap.device_gpu_percent != null;
}

fn paintProcessRow(c: *b.C, index: usize, row_r: b.R) !void {
    const f = b.Frame.get(c);
    const mon = &f.s.monitor;
    const snap = mon.snapshot orelse return;
    if (index >= snap.processes.len) return;
    const proc = snap.processes[index];
    const p = c.palette;
    const a = c.temp();

    const content_r = rect(row_r.x, row_r.y, @max(0, row_r.w - mon.col_scroll_pad), row_r.h);
    const col = Columns.fromRight(content_r.right());

    const row_hit = try c.control(w.childId(b.id("monitor.row"), proc.pid), content_r, true);
    if (row_hit.hovered) {
        try c.box(content_r.inset(.{ .top = 1, .bottom = 1 }), 8, b.ui.glass.glassHoverBg(p));
        mon.hovered_proc = index;
        mon.hovered_anchor = content_r;
    }
    // Role status dot
    try c.box(rect(content_r.x + 4, content_r.y + 10.5, 6, 6), 3, roleColor(p, proc.role));
    // Primary title + secondary PID & command
    const title_x = content_r.x + 16;
    const title_w = @max(40, col.cpu - title_x - 6);
    try c.labelWeight(rect(title_x, content_r.y + 4, title_w, 18), roleLabel(f, proc), 12, .medium, p.text, false);
    const sub = try std.fmt.allocPrint(a, "PID {d} · {s}", .{ proc.pid, proc.cmdline });
    try c.labelStyled(rect(title_x, content_r.y + 21, title_w, 15), sub, .{ .px = 10.5, .mono = true, .color = p.text_subtle });

    // Tabular CPU / Memory / GPU columns
    const p_cpu = if (proc.cpu_time_ns == null) "—" else if (snap.has_rate_delta) try formatPercent(a, proc.cpu_percent) else "…";
    const p_cpu_ink = if (proc.cpu_time_ns == null or !snap.has_rate_delta)
        p.text_subtle
    else if (proc.cpu_percent >= 50)
        p.fail_accent
    else if (proc.cpu_percent >= 20)
        p.wait_accent
    else if (proc.cpu_percent >= 0.5)
        p.text
    else
        p.text_muted;
    try c.labelStyled(rect(col.cpu, content_r.y, cpu_col_w, content_r.h), p_cpu, .{
        .px = 11.5,
        .weight = .medium,
        .mono = true,
        .tnum = true,
        .align_x = .right,
        .color = p_cpu_ink,
    });

    const p_mem = try memoryValue(a, proc.memory_bytes);
    try c.labelStyled(rect(col.memory, content_r.y, mem_col_w, content_r.h), p_mem, .{
        .px = 11.5,
        .weight = .medium,
        .mono = true,
        .tnum = true,
        .align_x = .right,
        .color = p.text,
    });

    const p_gpu = if (proc.has_gpu)
        (if (snap.has_rate_delta) try formatPercent(a, proc.gpu_percent) else "…")
    else
        "—";
    const p_gpu_ink = if (!proc.has_gpu)
        p.text_subtle
    else if (snap.has_rate_delta and proc.gpu_percent >= 0.5)
        p.info
    else
        p.text_muted;
    try c.labelStyled(rect(col.gpu, content_r.y, gpu_col_w, content_r.h), p_gpu, .{
        .px = 11.5,
        .weight = .medium,
        .mono = true,
        .tnum = true,
        .align_x = .right,
        .color = p_gpu_ink,
    });
}

fn paintPopoverContent(c: *b.C, panel: b.R) !void {
    const f = b.Frame.get(c);
    const s = f.s;
    const mon = &s.monitor;
    const p = c.palette;
    const a = c.temp();
    const r = panel.inset(.symmetric(15, 13));

    // 1. Header: icon + title + process count + manual refresh button
    try c.icon(.cpu, rect(r.x, r.y + 3, 14, 14), p.accent);
    try c.labelWeight(rect(r.x + 21, r.y, r.w * 0.48, 20), s.tr("Runtime monitor", "运行指标"), 13.5, .semibold, p.text, false);

    const ref_r = rect(r.right() - 22, r.y - 1, 22, 22);
    if ((try w.iconButton(c, b.id("monitor.refresh"), ref_r, .refresh_cw, .{
        .tooltip = s.tr("Refresh now", "立即刷新"),
        .icon_size = 12.5,
    })).clicked) {
        // Re-measure the panel and paint its rows from the same snapshot.
        mon.refresh_requested = true;
        c.requestFrame();
    }
    const snap = mon.snapshot orelse pm.Snapshot{};
    const proc_count = snap.processes.len;
    const count_lbl = if (s.language == .zh_CN)
        try std.fmt.allocPrint(a, "{d} 个进程", .{proc_count})
    else if (proc_count == 1)
        "1 process"
    else
        try std.fmt.allocPrint(a, "{d} processes", .{proc_count});
    try c.labelStyled(rect(r.x + 158, r.y, @max(0, ref_r.x - r.x - 164), 20), count_lbl, .{
        .px = 11,
        .tnum = true,
        .color = p.text_subtle,
        .align_x = .right,
    });

    const tile_w = (r.w - 14) / 3;
    var tile = rect(r.x, r.y + 29, tile_w, 52);
    const cpu_val = if (snap.has_rate_delta) try formatPercent(a, snap.total_cpu_percent) else "…";
    const cpu_ink = if (snap.total_cpu_percent >= 75) p.fail_accent else if (snap.total_cpu_percent >= 35) p.wait_accent else p.accent;
    try metricTile(c, tile, s.tr("CPU usage", "CPU 占用"), cpu_val, cpu_ink);

    tile.x += tile_w + 7;
    try metricTile(c, tile, memoryLabel(s, snap.memory_metric, false), try memoryValue(a, snap.total_memory_bytes), p.text);

    tile.x += tile_w + 7;
    const gpu_label = if (!snap.has_proc_gpu and snap.device_gpu_percent != null) s.tr("Device GPU", "整卡占用") else s.tr("GPU usage", "GPU 占用");
    try metricTile(c, tile, gpu_label, try gpuValue(a, snap), p.info);

    var y = tile.bottom() + 9;

    // 3. Compact GPU hardware summary line (when GPU info is available)
    if (hasDeviceLine(snap)) {
        var info_buf: std.ArrayList(u8) = .empty;
        if (snap.device_gpu_name.len > 0) {
            try info_buf.appendSlice(a, snap.device_gpu_name);
        } else {
            try info_buf.appendSlice(a, "GPU");
        }
        if (snap.device_gpu_percent) |dp| {
            try info_buf.print(a, " · {s} {d:.0}%", .{ s.tr("Device", "整卡"), dp });
        }
        try c.labelStyled(rect(r.x, y, r.w, 16), info_buf.items, .{ .px = 10.5, .mono = true, .tnum = true, .color = p.text_subtle });
        y += 21;
    }
    // 4. Divider + Table column header
    try c.box(rect(r.x, y, r.w, 1), 0, p.border_subtle);
    y += 7;

    const list_y = y + 22;
    const list_r = rect(r.x, list_y, r.w, @max(40, r.bottom() - list_y));
    const content_h = b.num(snap.processes.len) * proc_row_h;
    const scrollable = content_h > list_r.h + 0.5;
    const scroll_pad: f32 = if (scrollable) 10 else 0;
    mon.col_scroll_pad = scroll_pad;

    const col = Columns.fromRight(r.right() - scroll_pad);
    const name_w = @max(60, col.cpu - r.x - 8);

    try c.labelWeight(rect(r.x, y, name_w, 18), s.tr("Process", "进程"), 11, .medium, p.text_muted, false);
    try c.labelStyled(rect(col.cpu, y, cpu_col_w, 18), "CPU", .{ .px = 10.5, .weight = .medium, .color = p.text_subtle, .align_x = .right });
    try c.labelStyled(rect(col.memory, y, mem_col_w, 18), memoryLabel(s, snap.memory_metric, true), .{ .px = 10.5, .weight = .medium, .color = p.text_subtle, .align_x = .right });
    try c.labelStyled(rect(col.gpu, y, gpu_col_w, 18), "GPU", .{ .px = 10.5, .weight = .medium, .color = p.text_subtle, .align_x = .right });

    // 5. Scrollable process rows (VirtualList owns wheel routing, smooth scrolling, and scrollbar drag)
    const scroll_id = b.id("monitor.list.scroll");
    mon.hovered_proc = null;
    if (snap.processes.len == 0) {
        try c.label(rect(list_r.x, list_r.y + 8, list_r.w, 22), s.tr("No active Kephal processes found.", "未检测到活跃进程。"), 12, p.text_subtle, false);
    } else {
        const list = mon.ensureList(s.allocator);
        const first = c.scene.items.items.len;
        try w.virtualListView(c, scroll_id, list_r, list, snap.processes.len, paintProcessRow);
        if (b.ui.gpu.tracks_drawables and scrollable) c.scene.markOverlayRows(first, c.pixels(list_r));
        if (mon.hovered_proc) |idx| if (idx < snap.processes.len) {
            const hp = snap.processes[idx];
            const elapsed = c.now - c.hover_since;
            if (elapsed >= 0.45) {
                try w.tooltip(c, mon.hovered_anchor, try processTip(a, s, snap.memory_metric, hp));
            } else {
                c.scheduleWake(0.45 - elapsed);
            }
        };
    }
}

pub fn popover(f: *b.Frame) !void {
    const mon = &f.s.monitor;
    const mounted = w.popoverMounted(f.c, popover_id);
    if (!mon.open and !mounted) {
        if (!mon.freeze_snapshot and mon.snapshot != null) mon.clear(f.s.allocator);
        return;
    }

    if (mon.anchor.isEmpty()) {
        mon.close(f.s.allocator);
        return;
    }

    if (mon.open and (mon.refresh_requested or f.c.now >= mon.nextSampleAt())) refreshNow(f);

    _ = try w.popover(f.c, popover_id, mon.anchor, .{
        .w = panel_w,
        .h = panel_h,
        .align_end = true,
        .radius = 16,
    }, &mon.open, paintPopoverContent);

    if (mon.open and !mon.freeze_snapshot) {
        f.c.scheduleRefresh(mon.nextSampleAt() - f.c.now);
    } else if (!mon.open and !w.popoverMounted(f.c, popover_id) and !mon.freeze_snapshot) {
        mon.clear(f.s.allocator);
    }
}

test "formatBytes formats B, KiB, MiB and GiB cleanly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("0 B", try formatBytes(a, 0));
    try std.testing.expectEqualStrings("512 B", try formatBytes(a, 512));
    try std.testing.expectEqualStrings("64 KiB", try formatBytes(a, 64 * 1024));
    try std.testing.expectEqualStrings("42.5 MiB", try formatBytes(a, 42 * 1024 * 1024 + 512 * 1024));
    try std.testing.expectEqualStrings("142 MiB", try formatBytes(a, 142 * 1024 * 1024));
    try std.testing.expectEqualStrings("1.50 GiB", try formatBytes(a, 1536 * 1024 * 1024));
}

test "runtime monitor labels the sampled memory metric and keeps shared pages in the tooltip only" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state = try b.WorkbenchState.init(t.allocator);
    defer state.deinit();
    const proc = pm.ProcessInfo{
        .pid = 42,
        .ppid = 9,
        .role = .gui,
        .name = &.{},
        .label = &.{},
        .cmdline = try a.dupe(u8, "kephal-gui.exe"),
        .memory_bytes = 57 << 20,
        .resident_bytes = 145 << 20,
        .cpu_time_ns = 0,
        .gpu_time_ns = 0,
    };
    state.language = .zh_CN;
    try t.expectEqualStrings("私有工作集", memoryLabel(&state, .private_working_set, false));
    try t.expectEqualStrings("私有工作集", memoryLabel(&state, .private_working_set, true));
    try t.expectEqualStrings("工作集", memoryLabel(&state, .working_set, false));
    try t.expectEqualStrings("57.0 MiB", try memoryValue(a, proc.memory_bytes));
    try t.expectEqualStrings("0 B", try memoryValue(a, 0));
    try t.expectEqualStrings("—", try memoryValue(a, null));
    try t.expectEqualStrings("PID 42 (PPID 9) · 含共享页的工作集 145 MiB · kephal-gui.exe", try processTip(a, &state, .private_working_set, proc));
    try t.expectEqualStrings("分摊内存 (PSS)", memoryLabel(&state, .pss, false));
    try t.expectEqualStrings("内存足迹", memoryLabel(&state, .physical_footprint, true));
    try t.expectEqualStrings("PID 42 (PPID 9) · 常驻内存 (RSS) 145 MiB · kephal-gui.exe", try processTip(a, &state, .pss, proc));
    state.language = .en;
    try t.expectEqualStrings("Private working set", memoryLabel(&state, .private_working_set, false));
    try t.expectEqualStrings("Private WS", memoryLabel(&state, .private_working_set, true));
    try t.expectEqualStrings("Working set", memoryLabel(&state, .working_set, true));
    try t.expectEqualStrings("Memory", memoryLabel(&state, .platform_default, false));
    try t.expectEqualStrings("PID 42 (PPID 9) · kephal-gui.exe", try processTip(a, &state, .working_set, proc));
    try t.expectEqualStrings("PSS", memoryLabel(&state, .pss, true));
    try t.expectEqualStrings("Physical footprint", memoryLabel(&state, .physical_footprint, false));
    try t.expectEqualStrings("RSS", memoryLabel(&state, .rss, true));
    try t.expectEqualStrings("PID 42 (PPID 9) · Resident size (RSS) 145 MiB · kephal-gui.exe", try processTip(a, &state, .physical_footprint, proc));
    try t.expectEqualStrings("PID 42 (PPID 9) · kephal-gui.exe", try processTip(a, &state, .rss, proc));
}

test "GPU allocations never turn into utilization or device-wide memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sample = pm.Snapshot{ .self_gpu_mem_bytes = 24 << 20, .device_gpu_mem_bytes = 256 << 20 };
    try std.testing.expectEqualStrings("—", try gpuValue(a, sample));
    try std.testing.expect(!hasDeviceLine(sample));
    sample.device_gpu_percent = 12;
    try std.testing.expectEqualStrings("12.0%", try gpuValue(a, sample));
    sample.has_proc_gpu = true;
    try std.testing.expectEqualStrings("…", try gpuValue(a, sample));
    sample.has_rate_delta = true;
    try std.testing.expectEqualStrings("0.0%", try gpuValue(a, sample));
}

test "runtime monitor samples on demand when opened and frees state on close with zero idle polling" {
    const a = std.testing.allocator;
    const tester = try b.ui.tester.Tester.init(a, 1280, 820, false);
    defer tester.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    state.language = .zh_CN;
    var store = try b.Store.init(a, "monitor-test");
    defer store.deinit();
    try store.select("p", "t");
    const snap = try b.p.parse(b.p.Snapshot, a,
        \\{"Projects":[{"ID":"p","Name":"Kephal"}],"Threads":[{"ID":"t","ProjectID":"p","Title":"运行监控测试","Runtime":"pi","Model":"gemini-4-neon"}],"Timeline":[]}
    );
    try store.applySnapshot(snap, "t");

    const Host = struct {
        state: *b.WorkbenchState,
        store: *b.Store,
        fn paint(c: *b.C, r: b.R) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            _ = try b.paintChecked(c, h.state, h.store, r);
        }
        fn region(c: *b.C, id: u64) !b.R {
            for (c.layout.regions.items) |rg| if (rg.id == id) return rg.rect;
            return error.MissingControl;
        }
    };
    var host = Host{ .state = &state, .store = &store };
    tester.setView(Host.paint, &host);
    try tester.frame();
    try tester.frame();

    // Closed at rest: zero snapshot allocated, button visible in titlebar.
    try std.testing.expect(!state.monitor.open);
    try std.testing.expect(state.monitor.snapshot == null);
    const btn = try Host.region(tester.ctx, button_id);
    try std.testing.expect(!btn.isEmpty());
    for (b.titlebarExclusions(&state)) |r| {
        if (std.meta.eql(r, btn)) break;
    } else return error.MissingTitlebarExclusion;

    // Click to open -> samples live OS processes immediately on demand.
    try tester.click(btn.x + btn.w / 2, btn.y + btn.h / 2);
    try tester.frame();
    try tester.advance(280);
    try std.testing.expect(state.monitor.open);
    try std.testing.expect(state.monitor.snapshot != null);
    try std.testing.expect(state.monitor.snapshot.?.processes.len >= 1);
    const sampled_at = state.monitor.last_sample_at;
    try tester.advance(1300);
    try std.testing.expect(state.monitor.last_sample_at > sampled_at);
    try std.testing.expect(tester.ctx.next_wake_at > tester.ctx.now);
    const pop = try Host.region(tester.ctx, popover_id);
    try std.testing.expectEqual(panel_w, pop.w);
    try std.testing.expectEqual(panel_h, pop.h);
    const ref_btn = try Host.region(tester.ctx, b.id("monitor.refresh"));
    try tester.click(ref_btn.x + ref_btn.w / 2, ref_btn.y + ref_btn.h / 2);
    try tester.frame();

    // Escape closes the popover and immediately drops the in-memory snapshot.
    try tester.keyDown(.escape, .{});
    try tester.frame();
    try tester.advance(250);
    try std.testing.expect(!state.monitor.open);
    try std.testing.expect(state.monitor.snapshot == null);
    try std.testing.expect(state.monitor.list == null);
}

test "runtime monitor process list scrolls when wheel or trackpad events target a process row" {
    const a = std.testing.allocator;
    const tester = try b.ui.tester.Tester.init(a, 1280, 820, false);
    defer tester.deinit();
    var state = try b.WorkbenchState.init(a);
    defer state.deinit();
    state.language = .zh_CN;
    var store = try b.Store.init(a, "monitor-scroll-test");
    defer store.deinit();
    try store.select("p", "t");
    const snap = try b.p.parse(b.p.Snapshot, a,
        \\{"Projects":[{"ID":"p","Name":"Kephal"}],"Threads":[{"ID":"t","ProjectID":"p","Title":"滚动测试","Runtime":"pi","Model":"gemini-4-neon"}],"Timeline":[]}
    );
    try store.applySnapshot(snap, "t");

    // Seed 10 processes so content (400px) exceeds the 248px viewport and requires scrolling.
    var procs = try a.alloc(pm.ProcessInfo, 10);
    for (0..10) |i| {
        procs[i] = .{
            .pid = @intCast(1000 + i),
            .ppid = 1000,
            .role = if (i == 0) .gui else .child,
            .name = try std.fmt.allocPrint(a, "worker-{d}", .{i}),
            .label = try std.fmt.allocPrint(a, "Worker {d}", .{i}),
            .cmdline = try std.fmt.allocPrint(a, "kephal-worker --idx={d}", .{i}),
            .memory_bytes = 16 * 1024 * 1024,
            .resident_bytes = 48 * 1024 * 1024,
            .cpu_time_ns = 0,
            .gpu_time_ns = 0,
            .cpu_percent = 1.5,
            .gpu_mem_bytes = if (i == 0) 10 * 1024 * 1024 else 0,
            .gpu_percent = if (i == 0) 3.1 else 0,
            .has_gpu = i == 0,
        };
    }
    state.monitor.freeze_snapshot = true;
    state.monitor.snapshot = .{
        .processes = procs,
        .memory_metric = .private_working_set,
        .self_gpu_mem_bytes = procs[0].gpu_mem_bytes,
        .total_memory_bytes = 160 * 1024 * 1024,
        .total_cpu_percent = 15.0,
        .has_rate_delta = true,
    };

    const Host = struct {
        state: *b.WorkbenchState,
        store: *b.Store,
        fn paint(c: *b.C, r: b.R) !void {
            const h: *@This() = @ptrCast(@alignCast(c.user_data.?));
            _ = try b.paintChecked(c, h.state, h.store, r);
        }
        fn region(c: *b.C, id: u64) !b.R {
            for (c.layout.regions.items) |rg| if (rg.id == id) {
                const vis = rg.rect.intersect(rg.clip);
                if (!vis.isEmpty()) return vis;
            };
            return error.MissingControl;
        }
    };
    var host = Host{ .state = &state, .store = &store };
    tester.setView(Host.paint, &host);
    try tester.frame();
    try tester.frame();

    const btn = try Host.region(tester.ctx, button_id);
    try tester.click(btn.x + btn.w / 2, btn.y + btn.h / 2);
    try tester.frame();
    try tester.advance(280);

    // Row 0 is visible; row 9 is below the clipped viewport before scrolling.
    const row0 = try Host.region(tester.ctx, w.childId(b.id("monitor.row"), 1000));
    try std.testing.expectError(error.MissingControl, Host.region(tester.ctx, w.childId(b.id("monitor.row"), 1009)));

    // Scroll directly over row 0 (a child control inside the scroll region) with trackpad & wheel.
    const cx = row0.x + row0.w / 2;
    const cy = row0.y + row0.h / 2;
    try tester.moveMouse(cx, cy);
    try tester.frame();
    try tester.advance(500);
    try std.testing.expectEqual(@as(?usize, 0), state.monitor.hovered_proc);
    try tester.trackpad(cx, cy, 180);
    try tester.frame();
    try tester.advance(32);

    try std.testing.expect(state.monitor.list != null);
    try std.testing.expect(state.monitor.list.?.scroll_y > 100);
    // Row 9 is now visible inside the popover after scrolling!
    _ = try Host.region(tester.ctx, w.childId(b.id("monitor.row"), 1009));

    // Popover height stays fixed at `panel_h` regardless of process count or GPU hardware line.
    const pop_many = try Host.region(tester.ctx, popover_id);
    try std.testing.expectEqual(panel_h, pop_many.h);
    state.monitor.snapshot.?.processes = procs[0..1];
    state.monitor.snapshot.?.device_gpu_percent = 18;
    try tester.frame();
    const pop_one = try Host.region(tester.ctx, popover_id);
    try std.testing.expectEqual(panel_h, pop_one.h);
    state.monitor.snapshot.?.processes = procs;
}
